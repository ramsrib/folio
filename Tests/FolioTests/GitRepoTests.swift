import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Git repository awareness", .serialized)
struct GitRepoTests {
    private static func runGit(_ args: [String], in dir: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
    }

    private static func makeGitRepo() throws -> URL {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try runGit(["init", "-b", "main"], in: root)
        try runGit(["config", "user.email", "test@folio.local"], in: root)
        try runGit(["config", "user.name", "Folio Test"], in: root)
        try "tmp/\ndebug/\n*.secret.md\n".write(to: root.appendingPathComponent(".gitignore"),
                                                 atomically: true, encoding: .utf8)
        let docs = root.appendingPathComponent("docs")
        let tmp = root.appendingPathComponent("tmp/review")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try "# Plan v1\n\nOriginal paragraph.\n".write(to: docs.appendingPathComponent("plan.md"),
                                                        atomically: true, encoding: .utf8)
        try "# Scratch Report\n".write(to: tmp.appendingPathComponent("report.md"),
                                       atomically: true, encoding: .utf8)
        try runGit(["add", ".gitignore", "docs/plan.md"], in: root)
        try runGit(["commit", "-m", "initial"], in: root)
        return root.resolvingSymlinksInPath()
    }

    @Test("Gitignored directories are hidden from the tree by default, toggleable, and openable on demand")
    func gitignoreFilteringAndAdHocOpen() throws {
        let root = try Self.makeGitRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VaultStore(vault: root)
        store.start()

        #expect(store.git.isGitRepo)
        #expect(store.git.currentBranch == "main")
        #expect(store.files.map(\.relativePath) == ["docs/plan.md"])

        // Opening an ignored scratch file via external open still works cleanly!
        let reportURL = root.appendingPathComponent("tmp/review/report.md")
        store.handleExternal(urls: [reportURL])
        #expect(store.selection?.resolvingSymlinksInPath() == reportURL.resolvingSymlinksInPath())
        #expect(store.content == "# Scratch Report\n")
        #expect(store.isAdHocFile(store.selection!))
        #expect(!store.isSelectionMissing)

        // Flipping includeIgnoredFiles surfaces tmp/review/report.md in the tree too.
        store.includeIgnoredFiles = true
        store.refresh()
        #expect(store.files.map(\.relativePath).contains("tmp/review/report.md"))
    }

    @Test("Working tree changes show git status badges, dirty folders, and HEAD content")
    func gitStatusAndHeadContent() throws {
        let root = try Self.makeGitRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let planURL = root.appendingPathComponent("docs/plan.md")
        let draftURL = root.appendingPathComponent("docs/draft.md")
        try "# Plan v2\n\nUpdated paragraph.\n".write(to: planURL, atomically: true, encoding: .utf8)
        try "# New Draft\n".write(to: draftURL, atomically: true, encoding: .utf8)

        let store = VaultStore(vault: root)
        store.start()

        let indexedPlan = try #require(store.files.first { $0.relativePath == "docs/plan.md" }?.url)
        let indexedDraft = try #require(store.files.first { $0.relativePath == "docs/draft.md" }?.url)

        #expect(store.gitStatus(for: indexedPlan) == .modified)
        #expect(store.gitStatus(for: indexedDraft) == .untracked)
        #expect(store.folderHasChanges(indexedPlan.deletingLastPathComponent()))
        #expect(Set(store.changedFiles.map(\.relativePath)) == ["docs/plan.md", "docs/draft.md"])
        #expect(store.gitFileContent(for: indexedPlan, revision: "HEAD") == "# Plan v1\n\nOriginal paragraph.\n")
    }

    @Test("Worktree porcelain output parses main and agent worktrees cleanly")
    func worktreeParsing() {
        let raw = """
        worktree /tmp/example-repo
        HEAD 0447bb290d3e4d88efa350e826daee7d86ee7165
        branch refs/heads/main

        worktree /tmp/example-repo/.claude/worktrees/agent-abc
        HEAD 801fc40b92294bc5bfe48fd572968ef16143467d
        branch refs/heads/worktree-agent-abc

        """
        let current = URL(fileURLWithPath: "/tmp/example-repo", isDirectory: true)
        let wts = GitRepoService.parseWorktrees(raw, currentRoot: current)
        #expect(wts.count == 2)
        #expect(wts[0].isMain && wts[0].isCurrent && wts[0].branch == "main")
        #expect(!wts[1].isMain && !wts[1].isCurrent && wts[1].branch == "worktree-agent-abc")
    }
}
