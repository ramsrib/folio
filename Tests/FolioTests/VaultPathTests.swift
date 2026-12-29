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

    @MainActor
    @Test("Recent sidebar files group cleanly by Today, Yesterday, Last 7 Days, Last 30 Days, and Month")
    func recentDateGrouping() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 15, minute: 0)))
        let root = URL(fileURLWithPath: "/tmp/repo")
        func file(_ name: String, daysAgo: Int, hoursOffset: Int = 0) throws -> MarkdownFile {
            let d = try #require(cal.date(byAdding: .day, value: -daysAgo, to: now))
            let final = try #require(cal.date(byAdding: .hour, value: hoursOffset, to: d))
            return MarkdownFile(url: root.appendingPathComponent("\(name).md"), vaultRoot: root, modifiedAt: final)
        }

        let files = try [
            file("today-1", daysAgo: 0, hoursOffset: -1),
            file("today-2", daysAgo: 0, hoursOffset: -5),
            file("yesterday", daysAgo: 1),
            file("three-days", daysAgo: 3),
            file("ten-days", daysAgo: 10),
            file("november", daysAgo: 40),
        ]
        let groups = ContentView.groupRecentFiles(files, now: now, calendar: cal)
        #expect(groups.map(\.title) == ["Today", "Yesterday", "Last 7 Days", "Last 30 Days", "November 2026"])
        #expect(groups[0].files.map(\.name) == ["today-1", "today-2"])
        #expect(groups[1].files.map(\.name) == ["yesterday"])
        #expect(groups[2].files.map(\.name) == ["three-days"])
        #expect(groups[3].files.map(\.name) == ["ten-days"])
        #expect(groups[4].files.map(\.name) == ["november"])
    }

    @MainActor
    @Test("Interactive launch restores active note immediately before background indexing finishes")
    func interactiveLaunchRestoresActiveDocImmediately() async throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.md")
        let b = dir.appendingPathComponent("b.md")
        try "# Doc A\n\nBody of A.\n".write(to: a, atomically: true, encoding: .utf8)
        try "# Doc B\n\nSee [Doc A](a.md).\n".write(to: b, atomically: true, encoding: .utf8)

        let prevTabs = UserDefaults.standard.object(forKey: FolioDefaults.tabsByVault.key)
        let prevActive = UserDefaults.standard.object(forKey: FolioDefaults.activeByVault.key)
        let prevRecents = UserDefaults.standard.object(forKey: FolioDefaults.recentsByVault.key)
        defer {
            if let prevTabs { UserDefaults.standard.set(prevTabs, forKey: FolioDefaults.tabsByVault.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.tabsByVault.key) }
            if let prevActive { UserDefaults.standard.set(prevActive, forKey: FolioDefaults.activeByVault.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.activeByVault.key) }
            if let prevRecents { UserDefaults.standard.set(prevRecents, forKey: FolioDefaults.recentsByVault.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.recentsByVault.key) }
        }

        let key = VaultRef(dir).path
        UserDefaults.standard.set([key: [a.path, b.path]], forKey: FolioDefaults.tabsByVault.key)
        UserDefaults.standard.set([key: a.path], forKey: FolioDefaults.activeByVault.key)

        let store = VaultStore(vault: dir)
        store.startInteractive()

        // Immediately after startInteractive(), the active note & tabs are already ready for Frame 1.
        #expect(store.vaultURL == dir)
        #expect(store.selection?.lastPathComponent == "a.md")
        #expect(store.content.contains("Body of A."))
        #expect(store.openTabs.map(\.lastPathComponent) == ["a.md", "b.md"])
        #expect(!store.isSelectionMissing)

        // Background scan completes shortly after with full file list and backlinks.
        for _ in 0..<40 {
            if store.files.count == 2 && !store.backlinks.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.files.count == 2)
        #expect(store.backlinks.map(\.sourceName) == ["b"])
    }

    @MainActor
    @Test("Interactive launch reconciles symlinked and gitignored restored tabs without marking them missing")
    func interactiveLaunchReconcilesGitignoredAndSymlinkTabs() async throws {
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let real = scratch.appendingPathComponent("real-repo")
        let alias = scratch.appendingPathComponent("alias-repo")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        try "tmp/\n".write(to: real.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let normal = real.appendingPathComponent("doc.md")
        let ignored = real.appendingPathComponent("tmp/report.md")
        try "# Doc\n".write(to: normal, atomically: true, encoding: .utf8)
        try "# Ignored Report\n".write(to: ignored, atomically: true, encoding: .utf8)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.currentDirectoryURL = real
        p.arguments = ["init", "-q"]
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)

        let prevTabs = UserDefaults.standard.object(forKey: FolioDefaults.tabsByVault.key)
        let prevActive = UserDefaults.standard.object(forKey: FolioDefaults.activeByVault.key)
        defer {
            if let prevTabs { UserDefaults.standard.set(prevTabs, forKey: FolioDefaults.tabsByVault.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.tabsByVault.key) }
            if let prevActive { UserDefaults.standard.set(prevActive, forKey: FolioDefaults.activeByVault.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.activeByVault.key) }
        }

        let key = VaultRef(real).path
        let aliasDoc = alias.appendingPathComponent("doc.md")
        UserDefaults.standard.set([key: [aliasDoc.path, ignored.path]], forKey: FolioDefaults.tabsByVault.key)
        UserDefaults.standard.set([key: ignored.path], forKey: FolioDefaults.activeByVault.key)

        let store = VaultStore(vault: real)
        store.startInteractive()
        for _ in 0..<60 {
            if !store.isScanning && !store.files.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(!store.isScanning)
        #expect(store.openTabs.count == 2)
        for tab in store.openTabs {
            #expect(!store.isMissing(tab), "Restored tab \(tab.path) should not be marked missing")
        }
        let indexedDoc = try #require(store.files.first { $0.name == "doc" }?.id)
        #expect(store.openTabs.contains(indexedDoc), "Aliased tab should canonicalize to indexed URL")
        let ignoredTab = try #require(store.openTabs.first { $0.lastPathComponent == "report.md" })
        #expect(store.isAdHocFile(ignoredTab), "Restored gitignored file should be promoted to adHocFiles")
    }

    private func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
