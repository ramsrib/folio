import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Save safety", .serialized)
struct SaveSafetyTests {
    @MainActor
    private struct TempVault {
        let root: URL
        let store: VaultStore

        init(recoveryDirectory: URL? = nil) throws {
            _ = NSApplication.shared
            let temp = FileManager.default.temporaryDirectory
            let path = try #require(temp.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            root = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("folio-save-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            store = VaultStore(vault: root, recoveryDirectory: recoveryDirectory)
        }

        func file(_ name: String) -> URL { root.appendingPathComponent(name) }

        func write(_ text: String, to name: String) throws -> URL {
            let url = file(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        }

        func cleanup() {
            try? setWritable(true)
            try? FileManager.default.removeItem(at: root)
        }

        func setWritable(_ writable: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                                  ofItemAtPath: root.path)
        }

        func edit(_ text: String) {
            store.content = text
            store.contentEdited()
        }

        func conflictCopies() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains(" (conflict ") }
        }
    }

    @Test("Flushing immediately persists the text still waiting for the debounce")
    func flushPendingSave() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("latest edit")

        #expect(try String(contentsOf: note, encoding: .utf8) == "original")
        #expect(v.store.flushSave())
        #expect(try String(contentsOf: note, encoding: .utf8) == "latest edit")
        #expect(v.store.savedAt != nil)
    }

    @Test("Typing coalesces outline work while a flush or note switch publishes the current outline")
    func outlineFollowsDebounceAndSave() async throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let first = try v.write("# Original", to: "First.md")
        let second = try v.write("# Second", to: "Second.md")
        v.store.start()
        v.store.select(first)

        v.edit("# Intermediate")
        v.edit("# Latest")
        #expect(v.store.outline.map(\.title) == ["Original"])
        await eventually { v.store.outline.map(\.title) == ["Latest"] }
        #expect(v.store.outline.map(\.title) == ["Latest"])

        v.edit("# Saved")
        #expect(v.store.outline.map(\.title) == ["Latest"])
        #expect(v.store.flushSave())
        #expect(v.store.outline.map(\.title) == ["Saved"])

        v.edit("# On departure")
        v.store.select(second)
        #expect(v.store.outline.map(\.title) == ["Second"])
        try await Task.sleep(for: .milliseconds(400))
        #expect(v.store.outline.map(\.title) == ["Second"])
        #expect(try String(contentsOf: first, encoding: .utf8) == "# On departure")
    }

    @Test("Quitting attempts every window’s pending save even when one fails")
    func flushOpenWindows() throws {
        let locked = try TempVault()
        defer { locked.cleanup() }
        let writable = try TempVault()
        defer { writable.cleanup() }
        let first = try locked.write("first", to: "First.md")
        let second = try writable.write("second", to: "Second.md")
        let coordinator = WindowCoordinator()
        for (vault, note) in [(locked, first), (writable, second)] {
            vault.store.start()
            coordinator.register(vault.store, claimed: nil)
            vault.store.select(note)
            vault.edit("unsaved")
        }

        try locked.setWritable(false)
        #expect(!coordinator.flushOpenWindows())
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "unsaved")

        try locked.setWritable(true)
        #expect(coordinator.flushOpenWindows())
        #expect(try String(contentsOf: first, encoding: .utf8) == "unsaved")
    }

    @Test("Quit offers recovery after a failed save and releases the recovered draft")
    func quitRecoversAfterFailedSave() throws {
        let recovery = try TempVault()
        defer { recovery.cleanup() }
        let directory = recovery.file("Recovered Notes")
        let locked = try TempVault(recoveryDirectory: directory)
        defer { locked.cleanup() }
        let note = try locked.write("original", to: "Note.md")
        let coordinator = WindowCoordinator()
        locked.store.start()
        coordinator.register(locked.store, claimed: nil)
        locked.store.select(note)
        locked.edit("unsaved draft")
        try locked.setWritable(false)

        var shown = 0
        let mayQuit = coordinator.prepareToTerminate { alert in
            shown += 1
            #expect(alert.informativeText.contains(directory.path))
            #expect(alert.buttons.map(\.title) == ["OK", "Show in Finder"])
            return .alertFirstButtonReturn
        }
        #expect(mayQuit)
        #expect(shown == 1)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let copy = try #require(files.first)
        #expect(files.count == 1)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "unsaved draft")
        #expect(try String(contentsOf: note, encoding: .utf8) == "original")
        #expect(locked.store.flushSave())
        locked.store.closeTab(note)
        #expect(locked.store.selection == nil)
    }

    @Test("If recovery also fails, quitting keeps the draft open or lets the user explicitly discard it")
    func quitCanBeCanceledOrContinuedIfRecoveryFails() throws {
        let recovery = try TempVault()
        defer { recovery.cleanup() }
        let blocked = try recovery.write("A file cannot be a directory", to: "Blocked")
        let locked = try TempVault(recoveryDirectory: blocked)
        defer { locked.cleanup() }
        let note = try locked.write("original", to: "Note.md")
        let coordinator = WindowCoordinator()
        locked.store.start()
        coordinator.register(locked.store, claimed: nil)
        locked.store.select(note)
        locked.edit("unsaved draft")
        try locked.setWritable(false)

        let mayQuit = coordinator.prepareToTerminate { alert in
            #expect(alert.buttons.map(\.title) == ["Keep Folio Open", "Copy Edits", "Quit Without Saving"])
            return .alertFirstButtonReturn
        }
        #expect(!mayQuit)
        #expect(locked.store.content == "unsaved draft")
        #expect(coordinator.prepareToTerminate { _ in .alertThirdButtonReturn })
        #expect(try String(contentsOf: note, encoding: .utf8) == "original")
    }

    @Test("A failed save keeps the edit dirty and retries after permissions are restored")
    func failedSaveCanBeRetried() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        let other = try v.write("other note", to: "Other.md")
        v.store.start()
        v.store.select(note)
        v.edit("first edit")
        #expect(v.store.flushSave())
        let lastSave = try #require(v.store.savedAt)

        try v.setWritable(false)
        v.edit("second edit")
        #expect(!v.store.flushSave())
        #expect(v.store.savedAt == lastSave)
        #expect(v.store.fileOperationMessage?.contains("Note.md") == true)
        #expect(try String(contentsOf: note, encoding: .utf8) == "first edit")

        v.store.refresh()
        v.store.select(other)
        #expect(v.store.selection == note)
        #expect(v.store.content == "second edit")

        try v.setWritable(true)
        #expect(v.store.flushSave())
        #expect(try String(contentsOf: note, encoding: .utf8) == "second edit")
        #expect(try v.conflictCopies().isEmpty)
    }

    @Test("Saving through a symlink updates its target and preserves the link")
    func symlinkRoundTrip() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let target = try v.write("original", to: "AGENTS.md")
        let link = v.file("CLAUDE.md")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "AGENTS.md")
        v.store.start()
        v.store.select(link)
        #expect(v.store.content == "original")
        v.edit("updated")
        #expect(v.store.flushSave())

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "AGENTS.md")
        #expect(try String(contentsOf: target, encoding: .utf8) == "updated")
    }

    @Test("Saving preserves the original BOM and CRLF bytes", arguments: [true, false])
    func utf8RoundTrip(hasBOM: Bool) throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = v.file("Note.md")
        let bom: [UInt8] = hasBOM ? [0xEF, 0xBB, 0xBF] : []
        try Data(bom + Array("first\r\nsecond\r\n".utf8)).write(to: note)
        v.store.start()
        v.store.select(note)
        #expect(Array(v.store.content.utf8) == Array("first\r\nsecond\r\n".utf8))

        v.edit("first\r\nsecond\r\nthird\r\n")
        #expect(v.store.flushSave())
        #expect(try Data(contentsOf: note) == Data(bom + Array(v.store.content.utf8)))
    }

    @Test("Renaming a linked note rewrites a BOM-bearing source through its symlink")
    func renameRewriteKeepsBOMAndLink() async throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Old.md")
        let target = v.file("Source.txt")
        let link = v.file("Source.md")
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        try Data(bom + Array("[[Old]]\r\n".utf8)).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Source.txt")
        v.store.start()
        v.store.select(link)

        await v.store.rename(note, to: "New").value

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "Source.txt")
        #expect(try Data(contentsOf: target) == Data(bom + Array("[[New]]\r\n".utf8)))
        #expect(v.store.content == "[[New]]\r\n")
        v.edit("[[New|edited]]\r\n")
        #expect(v.store.flushSave())
        #expect(try v.conflictCopies().isEmpty)
    }

    @Test("An external write during the debounce leaves both versions on disk", arguments: [true, false])
    func pendingSaveHonorsExternalChange(flush: Bool) async throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("Folio draft")

        // Same size and timestamp as the original. Only the bytes changed.
        let mtime = try #require(FileManager.default.attributesOfItem(atPath: note.path)[.modificationDate] as? Date)
        try Data("external".utf8).write(to: note, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: note.path)
        v.store.refresh()
        #expect(v.store.content == "Folio draft")

        if flush { #expect(v.store.flushSave()) }
        else { try await eventually { try v.conflictCopies().count == 1 } }

        let copies = try v.conflictCopies()
        #expect(copies.count == 1)
        let copy = try #require(copies.first)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "Folio draft")
        #expect(try String(contentsOf: note, encoding: .utf8) == "external")
        #expect(v.store.content == "external")
        #expect(v.store.files.contains { $0.id == copy })
        #expect(v.store.fileOperationMessage?.contains(copy.lastPathComponent) == true)

        v.edit("edit on top of external version")
        #expect(v.store.flushSave())
        #expect(try String(contentsOf: note, encoding: .utf8) == "edit on top of external version")
        #expect(try v.conflictCopies() == [copy])
    }

    @Test("A failed conflict copy leaves both versions available for a retry")
    func failedConflictCopyCanBeRetried() throws {
        let recovery = try TempVault()
        defer { recovery.cleanup() }
        let blocker = try recovery.write("A file cannot be used as a recovery directory", to: "Blocked")
        let v = try TempVault(recoveryDirectory: blocker)
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("Folio draft")
        try Data("external".utf8).write(to: note, options: .atomic)
        try v.setWritable(false)

        #expect(!v.store.flushSave())
        v.store.refresh()
        #expect(v.store.content == "Folio draft")
        #expect(try String(contentsOf: note, encoding: .utf8) == "external")
        #expect(try v.conflictCopies().isEmpty)

        try v.setWritable(true)
        #expect(v.store.flushSave())
        let copy = try #require(v.conflictCopies().first)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "Folio draft")
    }

    @Test("An identical edit already on disk needs no conflict copy")
    func matchingDiskEditNeedsNoCopy() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("same edit")
        _ = try v.write("same edit", to: "Note.md")

        #expect(v.store.flushSave())
        #expect(v.store.savedAt != nil)
        #expect(try v.conflictCopies().isEmpty)
    }

    @Test("Deleting a note externally preserves its pending edit in a sibling without recreating it")
    func externalDeletionKeepsDraft() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("Folio draft")
        try FileManager.default.removeItem(at: note)

        v.store.refresh()

        #expect(v.store.isSelectionMissing)
        #expect(!FileManager.default.fileExists(atPath: note.path))
        let copy = try #require(v.conflictCopies().first)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "Folio draft")
    }

    @Test("A renamed note folder leaves the original untouched and saves the draft to the vault root")
    func movedParentRecoversToVaultRoot() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let parent = v.file("sub")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let note = try v.write("original", to: "sub/Note.md")
        let other = try v.write("other", to: "Other.md")
        v.store.start()
        v.store.select(note)
        v.edit("Folio draft")
        try FileManager.default.moveItem(at: parent, to: v.file("moved"))

        v.store.refresh()
        #expect(v.store.flushSave())
        #expect(try String(contentsOf: v.file("moved/Note.md"), encoding: .utf8) == "original")
        #expect(!FileManager.default.fileExists(atPath: parent.path))
        v.store.select(other)
        #expect(v.store.selection == other)
        let copy = try #require(v.conflictCopies().first)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "Folio draft")
        #expect(try v.conflictCopies().count == 1)
    }

    @Test("A failed move to Trash leaves the selected tab and text open")
    func trashFailureKeepsTab() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        try v.setWritable(false)

        v.store.delete(note)

        #expect(v.store.openTabs == [note])
        #expect(v.store.selection == note)
        #expect(v.store.content == "original")
        #expect(try String(contentsOf: note, encoding: .utf8) == "original")
        #expect(v.store.fileOperationMessage?.contains("Trash") == true)
    }

    @Test("Moving an edited symlink to Trash first saves its pending text")
    func trashFlushesPendingNote() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let target = try v.write("original", to: "Original.md")
        let link = v.file("Link.md")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Original.md")
        v.store.start()
        v.store.select(link)
        v.edit("pending edit")

        v.store.delete(link)

        #expect(v.store.openTabs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: link.path))
        #expect(try String(contentsOf: target, encoding: .utf8) == "pending edit")
    }

    @Test("A save replaces the source note’s tags and backlinks immediately")
    func saveReindexesNote() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let source = try v.write("[[Before]] #old", to: "Source.md")
        let before = try v.write("before", to: "Before.md")
        let after = try v.write("after", to: "After.md")
        v.store.start()
        v.store.select(before)
        #expect(v.store.backlinks.map(\.source) == [source])
        #expect(v.store.notes(forTag: "old").map(\.id) == [source])

        v.store.select(source)
        v.edit("---\r\ntags: ['new']\r\n---\r\n[[After]]")
        #expect(v.store.flushSave())

        #expect(v.store.notes(forTag: "old").isEmpty)
        #expect(v.store.notes(forTag: "new").map(\.id) == [source])
        v.store.select(before)
        #expect(v.store.backlinks.isEmpty)
        v.store.select(after)
        #expect(v.store.backlinks.map(\.source) == [source])
    }

    @Test("A non-UTF-8 note is present and read-only until replaced with valid UTF-8")
    func nonUTF8IsNotMissing() throws {
        let v = try TempVault()
        defer { v.cleanup() }
        let note = v.file("Note.md")
        let invalid = Data([0xFF, 0xFE, 0xFF])
        try invalid.write(to: note)
        v.store.start()
        v.store.select(note)

        #expect(v.store.noteReadIssue == .invalidUTF8)
        #expect(!v.store.isSelectionMissing)
        #expect(v.store.isSelectionReadOnly)
        v.edit("must never replace invalid bytes")
        v.store.flushSave()
        #expect(try Data(contentsOf: note) == invalid)

        _ = try v.write("now UTF-8", to: "Note.md")
        v.store.refresh()
        #expect(v.store.noteReadIssue == nil)
        #expect(!v.store.isSelectionReadOnly)
        #expect(v.store.content == "now UTF-8")
    }

    @Test("Backgrounding with a failed save leaves one recovery copy and keeps the draft open")
    func backgroundFlushPreserves() throws {
        let recovery = try TempVault()
        defer { recovery.cleanup() }
        let directory = recovery.file("Recovered Notes")
        let v = try TempVault(recoveryDirectory: directory)
        defer { v.cleanup() }
        let note = try v.write("original", to: "Note.md")
        v.store.start()
        v.store.select(note)
        v.edit("unsaved draft")
        try v.setWritable(false)

        #expect(!v.store.flushSaveOrPreserve())
        #expect(!v.store.flushSaveOrPreserve())   // inactive → background: still one copy
        let copies = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(copies.count == 1)
        #expect(try String(contentsOf: #require(copies.first), encoding: .utf8) == "unsaved draft")
        #expect(v.store.content == "unsaved draft")
        #expect(v.store.hasUnsavedEdits)

        try v.setWritable(true)
        #expect(v.store.flushSaveOrPreserve())
        #expect(try String(contentsOf: note, encoding: .utf8) == "unsaved draft")
    }
}
