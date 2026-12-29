import Foundation
import os

enum GitFileStatus: String, Equatable, Sendable {
    case modified = "M"
    case added = "A"
    case untracked = "?"
    case renamed = "R"

    var badge: String { rawValue }
}

struct GitWorktree: Identifiable, Equatable, Sendable {
    let path: URL
    let branch: String?
    let headShort: String
    let isMain: Bool
    let isCurrent: Bool

    var id: String { path.path }

    var displayName: String {
        if let branch, !branch.isEmpty { return branch }
        return "\(path.lastPathComponent) (\(headShort))"
    }
}

struct GitRepoSnapshot: Equatable, Sendable {
    let isGitRepo: Bool
    let currentBranch: String?
    /// Gitignored relative paths from `git ls-files --others --ignored --exclude-standard --directory`.
    /// Directories end with `/`; files do not.
    let ignoredFiles: Set<String>
    let ignoredDirs: Set<String>
    /// Repo-relative path → working-tree git status.
    let fileStatuses: [String: GitFileStatus]
    /// All worktrees belonging to this repository (`git worktree list`).
    let worktrees: [GitWorktree]

    static let nonRepo = GitRepoSnapshot(
        isGitRepo: false, currentBranch: nil,
        ignoredFiles: [], ignoredDirs: [],
        fileStatuses: [:], worktrees: []
    )

    /// Whether `relativePath` (no leading slash) is ignored by `.gitignore`.
    func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        guard isGitRepo else { return false }
        let normalized = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        if isDirectory {
            if ignoredDirs.contains(normalized) { return true }
        } else {
            if ignoredFiles.contains(normalized) { return true }
        }
        // Check ancestor directories (e.g. `tmp/a/b.md` when `tmp` is in `ignoredDirs`).
        var prefix = ""
        for comp in normalized.split(separator: "/").dropLast() {
            prefix = prefix.isEmpty ? String(comp) : prefix + "/" + comp
            if ignoredDirs.contains(prefix) { return true }
        }
        return false
    }
}

/// Fast, read-only git inspection for a repository root. All calls are safe on
/// non-git directories (returning `.nonRepo` / `nil` immediately).
enum GitRepoService {
    /// Load `.gitignore` entries, working-tree statuses, current branch, and
    /// sibling worktrees for `root`.
    nonisolated static func loadSnapshot(for root: URL) -> GitRepoSnapshot {
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard hasGitAncestor(for: resolvedRoot) else { return .nonRepo }
        guard let topLevel = runGit(["rev-parse", "--show-toplevel"], in: resolvedRoot)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !topLevel.isEmpty else {
            return .nonRepo
        }

        // Prefix from git top-level down to `root` if `root` is a subfolder of a git repo.
        let topURL = URL(fileURLWithPath: topLevel).resolvingSymlinksInPath()
        let subPrefix: String
        if resolvedRoot.path == topURL.path {
            subPrefix = ""
        } else if resolvedRoot.path.hasPrefix(topURL.path + "/") {
            subPrefix = String(resolvedRoot.path.dropFirst(topURL.path.count + 1)) + "/"
        } else {
            subPrefix = ""
        }

        // Run the 4 independent read-only git queries concurrently (~3x faster launch).
        struct GitResults: Sendable {
            var branch: String?
            var rawIgnored: String?
            var rawStatus: String?
            var rawWorktrees: String?
        }
        let locked = OSAllocatedUnfairLock(initialState: GitResults())
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        group.enter()
        queue.async {
            let out = runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: resolvedRoot)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            locked.withLock { $0.branch = out }
            group.leave()
        }

        group.enter()
        queue.async {
            let out = runGit(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"],
                             in: resolvedRoot)
            locked.withLock { $0.rawIgnored = out }
            group.leave()
        }

        group.enter()
        queue.async {
            let out = runGit(["status", "--porcelain=v1", "-uall", "-z"], in: resolvedRoot)
            locked.withLock { $0.rawStatus = out }
            group.leave()
        }

        group.enter()
        queue.async {
            let out = runGit(["worktree", "list", "--porcelain"], in: resolvedRoot)
            locked.withLock { $0.rawWorktrees = out }
            group.leave()
        }

        group.wait()
        let results = locked.withLock { $0 }
        let branch = results.branch

        // 1. Gitignored paths (collapsed at directory boundaries — fast even on huge repos!)
        var ignoredFiles: Set<String> = []
        var ignoredDirs: Set<String> = []
        if let rawIgnored = results.rawIgnored {
            for entry in rawIgnored.split(separator: "\0") {
                let s = String(entry)
                guard !s.isEmpty else { continue }
                if s.hasSuffix("/") {
                    ignoredDirs.insert(String(s.dropLast()))
                } else {
                    ignoredFiles.insert(s)
                }
            }
        }

        // 2. Working-tree statuses (modified / added / untracked / renamed)
        var statuses: [String: GitFileStatus] = [:]
        if let rawStatus = results.rawStatus {
            let parts = rawStatus.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            var i = 0
            while i < parts.count {
                let entry = parts[i]
                i += 1
                guard entry.count >= 4 else { continue }
                let xy = String(entry.prefix(2))
                var repoPath = String(entry.dropFirst(3))
                // Renamed/copied entries emit an extra NUL-separated original path next
                if xy.contains("R") || xy.contains("C") {
                    i += 1
                }
                if !subPrefix.isEmpty {
                    guard repoPath.hasPrefix(subPrefix) else { continue }
                    repoPath = String(repoPath.dropFirst(subPrefix.count))
                }
                if let status = classifyPorcelain(xy) {
                    statuses[repoPath] = status
                }
            }
        }

        // 3. Worktrees
        let worktrees = parseWorktrees(
            results.rawWorktrees ?? "",
            currentRoot: resolvedRoot
        )

        return GitRepoSnapshot(
            isGitRepo: true,
            currentBranch: branch.flatMap { $0.isEmpty ? nil : $0 },
            ignoredFiles: ignoredFiles,
            ignoredDirs: ignoredDirs,
            fileStatuses: statuses,
            worktrees: worktrees
        )
    }

    /// Read a file's contents at a git revision (e.g. `"HEAD"`, commit hash, `"main"`).
    /// Returns nil if the file didn't exist at that revision or `root` is not a git repo.
    nonisolated static func fileContent(at relativePath: String, revision: String, in root: URL) -> String? {
        guard let (topURL, gitRelPath) = gitTopLevelAndPath(for: relativePath, in: root) else { return nil }
        return runGit(["show", "\(revision):\(gitRelPath)"], in: topURL)
    }

    /// Find the previous commit that actually modified `relativePath` (the 2nd entry
    /// in `git log -- <file>`), rather than blindly using repo-wide `HEAD~1`.
    nonisolated static func previousFileCommit(for relativePath: String, in root: URL) -> (hash: String, date: String, subject: String)? {
        guard let (topURL, gitRelPath) = gitTopLevelAndPath(for: relativePath, in: root),
              let raw = runGit(["log", "-n", "2", "--format=%H%x09%cs%x09%s", "--", gitRelPath], in: topURL)
        else { return nil }
        let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 2 else { return nil }
        let parts = lines[1].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let hash = String(parts[0])
        let date = String(parts[1])
        let subject = parts.count > 2 ? String(parts[2]) : ""
        return (hash, date, subject)
    }

    nonisolated private static func gitTopLevelAndPath(for relativePath: String, in root: URL) -> (URL, String)? {
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard let topLevel = runGit(["rev-parse", "--show-toplevel"], in: resolvedRoot)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !topLevel.isEmpty else { return nil }
        let topURL = URL(fileURLWithPath: topLevel).resolvingSymlinksInPath()
        let gitRelPath: String
        if resolvedRoot.path.hasPrefix(topURL.path + "/") {
            let prefix = String(resolvedRoot.path.dropFirst(topURL.path.count + 1))
            gitRelPath = prefix + "/" + relativePath
        } else {
            gitRelPath = relativePath
        }
        return (topURL, gitRelPath)
    }

    nonisolated private static func classifyPorcelain(_ xy: String) -> GitFileStatus? {
        if xy == "??" { return .untracked }
        if xy.contains("D") { return nil }
        if xy.contains("R") { return .renamed }
        if xy.contains("A") { return .added }
        if xy.contains("M") || xy.contains("U") { return .modified }
        return nil
    }

    nonisolated static func parseWorktrees(_ raw: String, currentRoot: URL) -> [GitWorktree] {
        var result: [GitWorktree] = []
        var path: String?
        var head = ""
        var branch: String?
        var index = 0

        func flush() {
            guard let p = path else { return }
            let url = URL(fileURLWithPath: p, isDirectory: true).resolvingSymlinksInPath()
            let short = String(head.prefix(7))
            let isCur = url.path == currentRoot.path
            result.append(GitWorktree(path: url, branch: branch, headShort: short,
                                      isMain: index == 0, isCurrent: isCur))
            index += 1
            path = nil; head = ""; branch = nil
        }

        for line in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let s = String(line)
            if s.isEmpty { flush(); continue }
            if s.hasPrefix("worktree ") { path = String(s.dropFirst("worktree ".count)) }
            else if s.hasPrefix("HEAD ") { head = String(s.dropFirst("HEAD ".count)) }
            else if s.hasPrefix("branch refs/heads/") { branch = String(s.dropFirst("branch refs/heads/".count)) }
            else if s.hasPrefix("branch ") { branch = String(s.dropFirst("branch ".count)) }
        }
        flush()
        return result
    }

    /// Fast zero-process check: walk ancestors for a `.git` dir (repo) or file (worktree).
    nonisolated private static func hasGitAncestor(for directory: URL) -> Bool {
        let fm = FileManager.default
        var cur = directory.standardizedFileURL
        while true {
            if fm.fileExists(atPath: cur.appendingPathComponent(".git").path) { return true }
            if cur.path == "/" || cur.path.isEmpty { return false }
            let parent = cur.deletingLastPathComponent().standardizedFileURL
            if parent.path == cur.path { return false }
            cur = parent
        }
    }

    /// Resolve a real installed git binary without ever triggering macOS's
    /// Command Line Tools installer popup on a fresh Mac via `/usr/bin/git` shim.
    nonisolated private static let resolvedGitPath: String? = {
        let fm = FileManager.default
        let directCandidates = [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
        for path in directCandidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        // Only fall back to /usr/bin/git if Xcode / CLT is actually present.
        if fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
            || fm.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git"),
           fm.isExecutableFile(atPath: "/usr/bin/git") {
            return "/usr/bin/git"
        }
        return nil
    }()

    nonisolated private static func runGit(_ args: [String], in directory: URL) -> String? {
        guard let gitPath = resolvedGitPath else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitPath)
        // Disable fsmonitor daemons and hooks so Folio remains 100% read-only and never
        // spawns repo-configured helper processes or takes locks.
        process.arguments = [
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-C", directory.path,
        ] + args
        var env = ProcessInfo.processInfo.environment
        // Never prompt for credentials, never take `.git/index.lock`, and never
        // trigger lazy network fetches on partial clones.
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_NO_LAZY_FETCH"] = "1"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
