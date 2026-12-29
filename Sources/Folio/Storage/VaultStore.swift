import Foundation
import SwiftUI
import os
#if os(macOS)
import AppKit
#endif

/// Owns the open vault (a folder of Markdown files), the folder tree, the link
/// index, and the currently-open note's text. The on-disk file is always the
/// source of truth; edits are written back (debounced) as plain UTF-8, lossless.
@MainActor
final class VaultStore: ObservableObject {
    @Published var vaultURL: URL?
    @Published private(set) var tree: [VaultNode] = []
    @Published private(set) var files: [MarkdownFile] = [] {   // flat, for lookup
        didSet { fileIDs = Set(files.map(\.id)) }
    }
    /// `files` as a set, plus any ad-hoc (gitignored/hidden) files explicitly opened
    /// via CLI, deep link, or relative document link.
    private var fileIDs: Set<URL> = []
    private var adHocFiles: Set<URL> = []
    @Published var selection: MarkdownFile.ID?
    @Published var content: String = ""
    @Published private(set) var noteReadIssue: NoteReadIssue?
    @Published private(set) var outline: [OutlineItem] = []
    @Published private(set) var backlinks: [Backlink] = []
    @Published var scrollRequest: Int?   // character offset for the reader to scroll to
    @Published private(set) var openTabs: [URL] = []   // open documents, in tab order
    @Published private(set) var recentVaults: [URL] = []
    /// Most-recently-opened docs for this repo, most-recent-first, deduped.
    @Published private(set) var recentFiles: [URL] = []
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var revision = 0
    /// Bumped when local image assets change on disk so open Markdown documents
    /// re-render cache-busted `folio-file://` URLs without rescanning the repo.
    @Published private(set) var assetRevision = 0
    @Published var sidebarRevealRequest: URL?
    @Published private(set) var git: GitRepoSnapshot = .nonRepo
    @Published private(set) var isScanning = false
    @Published var includeIgnoredFiles: Bool = false
    private var dirtyFolderPaths: Set<String> = []
    private(set) var source: (any DocumentSource)?

    var allNoteNames: [String] { files.map(\.name) }

    /// Static so the router can ask the same question before a store exists
    /// (`VaultResolver.fileTarget`) — one definition of "a note Folio can open".
    nonisolated private static let defaultMarkdownExtension = "md"
    nonisolated static let mdExtensions: Set<String> = [defaultMarkdownExtension, "markdown", "mdown", "mkd"]
    nonisolated static let htmlExtensions: Set<String> = ["html", "htm"]
    nonisolated static let supportedExtensions: Set<String> = mdExtensions.union(htmlExtensions)
    nonisolated static let assetExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg", "avif", "heic"]
    nonisolated private static let preferredMarkdownExtensions =
        [defaultMarkdownExtension] + mdExtensions.subtracting([defaultMarkdownExtension]).sorted()

    nonisolated static func isHTML(_ url: URL) -> Bool {
        htmlExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated static func isMarkdown(_ url: URL) -> Bool {
        mdExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated private static func markdownExtension(of path: String) -> String? {
        let ext = (path as NSString).pathExtension
        return mdExtensions.contains(ext.lowercased()) ? ext : nil
    }
    /// Dependency/build directories never worth scanning (so pointing a vault at a
    /// code project doesn't crawl node_modules and index package READMEs). Hidden
    /// dirs (.git, .build, .next, .venv, …) are already skipped via skipsHiddenFiles.
    nonisolated private static let ignoredDirs: Set<String> = [
        "node_modules", "vendor", "Pods", "bower_components", "__pycache__",
        "venv", "build", "dist", "out", "target", "DerivedData", "coverage",
    ]
    nonisolated private static func skipsEntry(_ name: String, isDirectory: Bool) -> Bool {
        name.hasPrefix(".") || (isDirectory && ignoredDirs.contains(name))
    }

    private var loadedURL: URL?
    private var diskBytes = Data()
    /// The last text read for each note, so one that disappears from disk stays
    /// readable instead of blanking. Kept for every open tab plus recent slack.
    private var lastKnownContent: [URL: String] = [:]
    /// Snapshot of each note when the user first viewed it in this session,
    /// enabling "vs. Last Viewed" inline diff when an agent revises the file.
    private var lastViewedSnapshot: [URL: String] = [:]
    private var contentCacheOrder: [URL: Int] = [:]
    private var contentCacheTick = 0
    private let contentCacheSlack = 8           // entries kept beyond the open tabs
    private var watcher: VaultWatcher?
    private var recentlyClosed: [URL] = []   // stack for "reopen closed tab"

    // Back/forward history. A single global stack (not per-tab) for v1 — simple and
    // predictable: it mirrors the order you visited notes in, regardless of which
    // tab they landed in. `isNavigatingHistory` suppresses the push while replaying
    // so goBack/goForward don't record themselves.
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var isNavigatingHistory = false
    private let historyCap = 100

    // Link index
    private var noteByName: [String: [URL]] = [:]     // lowercased basename -> urls
    private var backlinkMap: [URL: [Backlink]] = [:]  // target note -> inbound links
    private enum LinkKind: Sendable { case wikilink, localPath }
    private struct LinkRef: Sendable {
        let kind: LinkKind
        let target: String
        let context: String
    }
    private struct LinkCacheEntry: Sendable {
        let mtime: Date
        let refs: [LinkRef]
        let tags: [String]
    }
    private var linkCache: [URL: LinkCacheEntry] = [:]  // mtime-keyed cache
    private var backgroundRefreshTask: Task<Void, Never>?
    private var refreshGeneration = 0
    private var reindexedDuringBackground: Set<URL> = []
    @Published private(set) var tagsIndex: [String: [URL]] = [:]   // tag -> notes

    var allTags: [(tag: String, count: Int)] {
        tagsIndex.map { (tag: $0.key, count: $0.value.count) }.sorted {
            $0.count != $1.count ? $0.count > $1.count
                : $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending
        }
    }

    func notes(forTag tag: String) -> [MarkdownFile] {
        let urls = Set(tagsIndex[tag] ?? [])
        return files.filter { urls.contains($0.url) }
    }

    nonisolated private static let wikiRegex = try! NSRegularExpression(pattern: "\\[\\[([^\\]]+)\\]\\]")
    nonisolated private static let mdLinkRegex = try! NSRegularExpression(pattern: "(?<!!)\\[[^\\]\\n]+\\]\\(([^)\\s\\n]+)")

    /// - Parameter vault: the vault this window holds. `nil` means "whatever was
    ///   last open" — the launch case, and what a plain ⌘N gets.
    /// The vault this store was created for, loaded by `start()`.
    private let requestedVault: URL?

    init(vault: URL? = nil, includeIgnoredFiles: Bool = false) {
        requestedVault = vault
        self.includeIgnoredFiles = includeIgnoredFiles
        FolioDefaults.migrate()
        recentVaults = VaultResolver.recentVaultURLs
    }

    /// Load the vault this window was created for. Call once, after the window
    /// exists.
    ///
    /// A window with no vault named stays **empty** on macOS rather than silently
    /// reopening the last-used vault: which vaults open at launch is the
    /// coordinator's decision (it seeds from the session), and a fallback here
    /// makes every stray window masquerade as a real one.
    func start() {
        guard vaultURL == nil else { return }
        if let requestedVault, FileManager.default.fileExists(atPath: requestedVault.path) {
            setVault(requestedVault)
            return
        }
        #if !os(macOS)
        restoreVault()   // iOS is single-window: reopening the last vault is right there
        #endif
    }

    /// Fast interactive launch path for real macOS windows: restores the saved
    /// tabs and active document synchronously (<2ms) so the first frame paints
    /// real content immediately, then loads git status, folder tree, and link/tag
    /// indexes off the main thread.
    func startInteractive() {
        guard vaultURL == nil else { return }
        if let requestedVault, FileManager.default.fileExists(atPath: requestedVault.path) {
            setVaultInteractive(requestedVault)
            return
        }
        #if !os(macOS)
        restoreVault()
        #endif
    }

    /// Give a vault-less window its vault using the non-blocking interactive path.
    func adoptInteractive(_ url: URL) {
        #if os(macOS)
        precondition(vaultURL == nil, "a window never swaps its vault; open a window instead")
        #endif
        setVaultInteractive(url)
    }

    /// Give a vault-less window its vault. On macOS a window never swaps vaults —
    /// opening another vault opens a window — so this is the only legitimate way
    /// for a window to acquire one after birth.
    func adopt(_ url: URL) {
        #if os(macOS)
        precondition(vaultURL == nil, "a window never swaps its vault; open a window instead")
        #endif
        setVault(url)
    }

    @discardableResult
    func setVaultInteractive(_ url: URL) -> Bool {
        let previous = vaultURL
        if let previous { VaultSession.closed(VaultRef(previous)) }
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        vaultURL = url
        source = LocalRepoSource(rootURL: url)
        VaultSession.opened(VaultRef(url))
        UserDefaults.standard.set(url.path, forKey: FolioDefaults.vaultPath.key)
        addRecent(url)
        selection = nil; content = ""; loadedURL = nil; noteReadIssue = nil
        lastKnownContent = [:]; lastViewedSnapshot = [:]; contentCacheOrder = [:]; adHocFiles = []
        outline = []; backlinks = []; openTabs = []
        recentFiles = []
        backStack = []; forwardStack = []; updateHistoryFlags()
        restoreSessionFast()
        startWatching()
        refreshInBackground()
        return true
    }

    private func rebasedToVaultRoot(_ url: URL, root: URL) -> URL {
        let std = url.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if std.path.hasPrefix(rootPrefix) { return std }
        let resolvedRoot = VaultRef(root).path
        let resolvedRootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        let resolvedURL = VaultRef(std).path
        if resolvedURL.hasPrefix(resolvedRootPrefix) {
            let rel = String(resolvedURL.dropFirst(resolvedRootPrefix.count))
            return root.appendingPathComponent(rel).standardizedFileURL
        }
        return std
    }

    private func restoreSessionFast() {
        guard let root = vaultURL else { return }
        let key = VaultRef(root).path
        let fm = FileManager.default
        func existingURL(_ path: String) -> URL? {
            let raw = URL(fileURLWithPath: path)
            guard Self.supportedExtensions.contains(raw.pathExtension.lowercased()),
                  fm.fileExists(atPath: raw.path) else { return nil }
            let u = rebasedToVaultRoot(raw, root: root)
            return fm.fileExists(atPath: u.path) ? u : raw.standardizedFileURL
        }

        let savedTabs: [String] = restoreSessionValue(.tabsByVault, root: root, key: key) ?? []
        var seenTabs: Set<String> = []
        let restoredTabs = savedTabs.compactMap(existingURL).filter { seenTabs.insert(VaultRef($0).path).inserted }
        openTabs = restoredTabs
        // Mark existing restored tabs as present until the background scan finishes
        // so tabs never briefly flash struck-through on launch.
        for u in restoredTabs { fileIDs.insert(u) }

        let savedRecents: [String] = restoreSessionValue(.recentsByVault, root: root, key: key) ?? []
        var seenRecents: Set<String> = []
        recentFiles = savedRecents.compactMap(existingURL).filter { seenRecents.insert(VaultRef($0).path).inserted }

        let activePath: String? = restoreSessionValue(.activeByVault, root: root, key: key)
        if let active = activePath.flatMap(existingURL) {
            fileIDs.insert(active)
            select(active)
        } else if let first = openTabs.first {
            select(first)
        }
    }

    /// Reconcile fast-restored or pre-scan CLI paths once the indexed file list arrives:
    /// remap alias/symlink spellings onto canonical indexed URLs, deduplicate tabs, and
    /// promote existing non-indexed (gitignored/hidden) files to `adHocFiles`.
    private func reconcileRestoredPaths(with sortedFiles: [MarkdownFile]) {
        let byPath = Dictionary(sortedFiles.map { ($0.id.path, $0.id) }, uniquingKeysWith: { a, _ in a })
        let byResolved = Dictionary(sortedFiles.map { (VaultRef($0.id).path, $0.id) }, uniquingKeysWith: { a, _ in a })
        let fm = FileManager.default

        func canonicalize(_ url: URL) -> URL {
            if let exact = byPath[url.path] { return exact }
            if let viaReal = byResolved[VaultRef(url).path] { return viaReal }
            if fm.fileExists(atPath: url.path) {
                adHocFiles.insert(url)
            }
            return url
        }

        func dedupe(_ urls: [URL]) -> [URL] {
            var seen: Set<URL> = []
            var out: [URL] = []
            for u in urls {
                let c = canonicalize(u)
                if seen.insert(c).inserted { out.append(c) }
            }
            return out
        }

        func remapCache<T>(_ dict: [URL: T]) -> [URL: T] {
            var out: [URL: T] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                let c = canonicalize(k)
                if out[c] == nil || k == c { out[c] = v }
            }
            return out
        }

        let newTabs = dedupe(openTabs)
        if newTabs != openTabs { openTabs = newTabs }
        let newRecents = dedupe(recentFiles)
        if newRecents != recentFiles { recentFiles = newRecents }
        backStack = backStack.map(canonicalize)
        forwardStack = forwardStack.map(canonicalize)
        lastKnownContent = remapCache(lastKnownContent)
        lastViewedSnapshot = remapCache(lastViewedSnapshot)
        contentCacheOrder = remapCache(contentCacheOrder)

        if let sel = selection {
            let c = canonicalize(sel)
            if c != sel { selection = c }
        }
        if let loaded = loadedURL {
            loadedURL = canonicalize(loaded)
        }
    }

    private func refreshInBackground() {
        guard let root = vaultURL else { return }
        refreshGeneration &+= 1
        let gen = refreshGeneration
        let includeIgnored = includeIgnoredFiles
        let existingCache = linkCache
        reindexedDuringBackground = []
        isScanning = true
        let t0 = ContinuousClock.now

        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Stage 1: parallel git snapshot + recursive directory walk off-main (~45ms).
            let snapshot = GitRepoService.loadSnapshot(for: root)
            if Task.isCancelled { return }
            var flat: [MarkdownFile] = []
            let scannedTree = VaultStore.scanTree(root, root: root, git: snapshot,
                                                  includeIgnoredFiles: includeIgnored, flat: &flat)
            let sortedFiles = flat.sorted {
                $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
            }
            if Task.isCancelled { return }
            let tTree = ContinuousClock.now

            await MainActor.run { [weak self] in
                guard let self, self.refreshGeneration == gen, self.vaultURL == root else { return }
                self.git = snapshot
                self.tree = scannedTree
                self.files = sortedFiles
                self.adHocFiles.subtract(self.fileIDs)
                self.reconcileRestoredPaths(with: sortedFiles)
                self.rebuildDirtyFolders(root: root)
                self.isScanning = false
                self.reconcileOpenNote()
                self.revision &+= 1
            }

            // Stage 2: read & parse all Markdown files for backlinks/tags off-main.
            var newCache: [URL: LinkCacheEntry] = [:]
            newCache.reserveCapacity(sortedFiles.count)
            for f in sortedFiles where VaultStore.isMarkdown(f.url) {
                if Task.isCancelled { return }
                let mtime = (try? f.url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                if let cached = existingCache[f.url], cached.mtime == mtime {
                    newCache[f.url] = cached
                } else {
                    let info = VaultStore.extractLinkInfo(f.url)
                    newCache[f.url] = LinkCacheEntry(mtime: mtime, refs: info.refs, tags: info.tags)
                }
            }
            if Task.isCancelled { return }
            let tIndex = ContinuousClock.now

            await MainActor.run { [weak self] in
                guard let self, self.refreshGeneration == gen, self.vaultURL == root else { return }
                // Preserve any fresher per-note reindex that landed while Stage 2 was scanning.
                for touched in self.reindexedDuringBackground {
                    if let fresher = self.linkCache[touched] {
                        newCache[touched] = fresher
                    }
                }
                self.reindexedDuringBackground = []
                self.linkCache = newCache
                self.applyLinkIndexFromCache()
                self.updateBacklinks()
                let treeMs = (tTree - t0).ms, indexMs = (tIndex - tTree).ms
                let totalMs = (ContinuousClock.now - t0).ms
                Self.perfLog.debug("background refresh: \(totalMs)ms (tree \(treeMs)ms, index \(indexMs)ms, \(sortedFiles.count) files)")
            }
        }
    }

    @discardableResult
    func setVault(_ url: URL) -> Bool {
        let previous = vaultURL
        if let previous { VaultSession.closed(VaultRef(previous)) }
        vaultURL = url
        source = LocalRepoSource(rootURL: url)
        VaultSession.opened(VaultRef(url))
        UserDefaults.standard.set(url.path, forKey: FolioDefaults.vaultPath.key)
        addRecent(url)
        selection = nil; content = ""; loadedURL = nil; noteReadIssue = nil
        lastKnownContent = [:]; lastViewedSnapshot = [:]; contentCacheOrder = [:]; adHocFiles = []
        outline = []; backlinks = []; openTabs = []
        recentFiles = []
        backStack = []; forwardStack = []; updateHistoryFlags()
        refresh()
        startWatching()
        restoreSession()
        return true
    }

    private func addRecent(_ url: URL) {
        recentVaults.removeAll { $0.path == url.path }
        recentVaults.insert(url, at: 0)
        recentVaults = Array(recentVaults.prefix(10)).filter { FileManager.default.fileExists(atPath: $0.path) }
        UserDefaults.standard.set(recentVaults.map(\.path), forKey: FolioDefaults.recentVaults.key)
    }

    func clearRecentVaults() {
        recentVaults = []
        UserDefaults.standard.removeObject(forKey: FolioDefaults.recentVaults.key)
    }

    private func restoreVault() {
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        // iOS: resolve the security-scoped bookmark and begin access before reading.
        guard let data = UserDefaults.standard.data(forKey: FolioDefaults.vaultBookmark.key) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return }
        setVault(url, persistBookmark: stale)
        #else
        guard let path = UserDefaults.standard.string(forKey: FolioDefaults.vaultPath.key) else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        vaultURL = url
        VaultSession.opened(VaultRef(url))
        addRecent(url)
        refresh()
        startWatching()
        restoreSession()
        #endif
    }

    // MARK: - Session (tabs) persistence

    /// Restore the tabs + active note saved for this vault.
    private func restoreSession() {
        guard let root = vaultURL else { return }
        let key = VaultRef(root).path
        let byPath = Dictionary(files.map { ($0.id.path, $0.id) }, uniquingKeysWith: { a, _ in a })
        var resolvedPaths: [String: URL]?
        func indexedURL(_ path: String) -> URL? {
            if let url = byPath[path] { return url }
            // Old sessions can also spell the note paths through the vault alias.
            if resolvedPaths == nil {
                resolvedPaths = Dictionary(files.map { (VaultRef($0.id).path, $0.id) },
                                           uniquingKeysWith: { a, _ in a })
            }
            return VaultRef(path: path).flatMap { resolvedPaths?[$0.path] }
        }

        let savedTabs: [String] = restoreSessionValue(.tabsByVault, root: root, key: key) ?? []
        openTabs = savedTabs.compactMap(indexedURL)
        // Drop entries whose files no longer exist, as with restored tabs.
        let savedRecents: [String] = restoreSessionValue(.recentsByVault, root: root, key: key) ?? []
        recentFiles = savedRecents.compactMap(indexedURL)
        let activePath: String? = restoreSessionValue(.activeByVault, root: root, key: key)
        if let active = activePath.flatMap(indexedURL) {
            select(active)
        } else if let first = openTabs.first {
            select(first)
        }
    }

    private func restoreSessionValue<Value>(_ setting: FolioDefaults, root: URL, key: String) -> Value? {
        let defaults = UserDefaults.standard
        var values = defaults.dictionary(forKey: setting.key) as? [String: Value] ?? [:]
        if let value = values[key] { return value }
        // A relaunch can arrive via the real path even if it saved via a symlink.
        let legacyKey = values[root.path] != nil ? root.path : values.keys.sorted().first {
            VaultRef(path: $0)?.path == key
        }
        guard let legacyKey, let value = values.removeValue(forKey: legacyKey) else { return nil }
        values[key] = value
        defaults.set(values, forKey: setting.key)
        return value
    }

    private func persistSession() {
        pruneContentCache()
        guard let root = vaultURL else { return }
        let key = VaultRef(root).path
        var tabs = UserDefaults.standard.dictionary(forKey: FolioDefaults.tabsByVault.key) as? [String: [String]] ?? [:]
        tabs[key] = openTabs.map(\.path)
        UserDefaults.standard.set(tabs, forKey: FolioDefaults.tabsByVault.key)
        var active = UserDefaults.standard.dictionary(forKey: FolioDefaults.activeByVault.key) as? [String: String] ?? [:]
        active[key] = selection?.path
        UserDefaults.standard.set(active, forKey: FolioDefaults.activeByVault.key)
    }

    private func persistRecents() {
        guard let root = vaultURL else { return }
        var all = UserDefaults.standard.dictionary(forKey: FolioDefaults.recentsByVault.key) as? [String: [String]] ?? [:]
        all[VaultRef(root).path] = recentFiles.map(\.path)
        UserDefaults.standard.set(all, forKey: FolioDefaults.recentsByVault.key)
    }

    /// Close a tab; if it was active, activate a neighbor (or clear if last).
    func closeTab(_ url: URL) {
        guard let idx = openTabs.firstIndex(of: url) else { return }
        let wasActive = selection == url
        openTabs.remove(at: idx)
        recentlyClosed.append(url); trimClosed()
        if wasActive {
            selection = nil; loadedURL = nil
            if noteReadIssue != nil { noteReadIssue = nil }
            if !openTabs.isEmpty {
                select(openTabs[min(idx, openTabs.count - 1)])
            } else {
                content = ""; outline = []; backlinks = []
            }
        }
        persistSession()
    }

    /// Drag-reorder: move `src` to `dst`'s position.
    func reorderTab(from src: URL, to dst: URL) {
        guard let from = openTabs.firstIndex(of: src),
              let to = openTabs.firstIndex(of: dst), from != to else { return }
        openTabs.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        persistSession()
    }

    /// Vault-relative path for any file/folder in the vault (what Obsidian's
    /// "copy path" gives you); falls back to the absolute path outside the vault.
    func relativePath(for url: URL) -> String {
        guard let root = vaultURL?.path, url.path.hasPrefix(root + "/") else { return url.path }
        return String(url.path.dropFirst(root.count + 1))
    }

    /// Close every tab after `url` (browser convention), keeping `url` active if
    /// the previously active tab was among the closed.
    func closeTabsToTheRight(of url: URL) {
        guard let idx = openTabs.firstIndex(of: url), idx + 1 < openTabs.count else { return }
        let closedActive = selection.map { openTabs[(idx + 1)...].contains($0) } ?? false
        recentlyClosed.append(contentsOf: openTabs[(idx + 1)...]); trimClosed()
        openTabs.removeSubrange((idx + 1)...)
        if closedActive { select(url) } else { persistSession() }
    }

    func closeOtherTabs(keeping url: URL) {
        recentlyClosed.append(contentsOf: openTabs.filter { $0 != url }); trimClosed()
        openTabs = openTabs.contains(url) ? [url] : []
        if selection != url { select(url) } else { persistSession() }
    }

    func closeAllTabs() {
        recentlyClosed.append(contentsOf: openTabs); trimClosed()
        openTabs = []
        selection = nil; loadedURL = nil; content = ""; outline = []; backlinks = []
        if noteReadIssue != nil { noteReadIssue = nil }
        persistSession()
    }

    /// Re-open the most recently closed tab whose file still exists (⌘⇧T).
    func reopenClosedTab() {
        while let url = recentlyClosed.popLast() {
            if files.contains(where: { $0.id == url }) { select(url, inNewTab: true); return }
        }
    }

    /// Cycle the active tab (+1 next, -1 previous), wrapping around.
    func cycleTab(_ delta: Int) {
        guard let sel = selection, let idx = openTabs.firstIndex(of: sel), !openTabs.isEmpty else { return }
        select(openTabs[(idx + delta + openTabs.count) % openTabs.count])
    }

    /// Activate the Nth tab (0-based) — for ⌘1…⌘8. No-op if out of range.
    func activateTab(_ index: Int) {
        guard openTabs.indices.contains(index) else { return }
        select(openTabs[index])
    }

    /// Activate the last tab — ⌘9, the browser convention (jump to end, not #9).
    func activateLastTab() {
        if let last = openTabs.last { select(last) }
    }

    private func trimClosed() { if recentlyClosed.count > 20 { recentlyClosed.removeFirst(recentlyClosed.count - 20) } }

    private func startWatching() {
        watcher?.stop()
        watcher = nil
        refreshDebounce?.cancel()
        pendingEvents.removeAll()
        guard let root = vaultURL else { return }
        watcher = VaultWatcher(path: VaultRef(root).path) { [weak self] in self?.enqueueWatcherEvents($0) }
    }

    /// Watcher events arrive in bursts (git pull, an agent writing a batch of
    /// files). Accumulate them and process once per lull — and then, like
    /// Obsidian, patch the index *per changed file* instead of rescanning the
    /// vault, falling back to a full rescan only for structural changes.
    /// User-initiated actions still call `refresh()` directly.
    private var refreshDebounce: Task<Void, Never>?
    private var pendingEvents: [VaultEvent] = []

    private func enqueueWatcherEvents(_ events: [VaultEvent]) {
        pendingEvents.append(contentsOf: events)
        refreshDebounce?.cancel()
        refreshDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            let events = self.pendingEvents
            self.pendingEvents.removeAll()
            self.drainWatcherEvents(events)
        }
    }

    func drainWatcherEvents(_ events: [VaultEvent]) {
        guard !events.isEmpty else { return }

        switch classify(events) {
        case .nothing:
            break   // e.g. only unrelated tmp-file churn — neither index nor viewer cares
        case .assetChanged:
            assetRevision &+= 1
            Self.perfLog.debug("watcher: local image asset changed → assetRevision \(self.assetRevision)")
        case .fullRescan(let reason):
            Self.perfLog.debug("watcher: \(events.count) events → full rescan (\(reason))")
            assetRevision &+= 1
            refresh()
        case .reindex(let urls, let hasAssets):
            let t0 = ContinuousClock.now
            for url in urls { reindexNote(url) }
            if git.isGitRepo, let source {
                git = source.gitSnapshot()
            }
            updateBacklinks()
            if hasAssets { assetRevision &+= 1 }
            revision &+= 1
            Self.perfLog.debug("watcher: reindexed \(urls.count) note(s) in \((ContinuousClock.now - t0).ms)ms")
        }
    }

    private enum WatcherAction {
        case nothing
        case assetChanged
        case reindex(Set<URL>, hasAssets: Bool)
        case fullRescan(String)
    }

    /// Decide whether a burst of events can be handled by patching individual
    /// notes. Conservative: anything that might change the *set* of notes —
    /// directory events, coalescing overflow, a note appearing or disappearing
    /// (creates, deletes, and the rename half we can't pair) — falls back to a
    /// full rescan. Content-only changes to known notes are patched in place.
    private func classify(_ events: [VaultEvent]) -> WatcherAction {
        guard let root = vaultURL else { return .nothing }
        let resolvedRoot = VaultRef(root)
        let prefixLength = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path.count : resolvedRoot.path.count + 1
        var changed: Set<URL> = []
        var sawAssetChange = false
        let known = Dictionary(files.map { ($0.relativePath, $0.id) }, uniquingKeysWith: { a, _ in a })
        for event in events {
            if event.requiresRescan { return .fullRescan("watcher overflow or root change") }
            let path = URL(fileURLWithPath: event.path).standardizedFileURL.path
            if path == resolvedRoot.path { return .fullRescan("vault root change") }
            guard resolvedRoot.contains(path) else { continue }
            let relative = String(path.dropFirst(prefixLength))
            let components = relative.split(separator: "/")
            if components.dropLast().contains(where: { Self.skipsEntry(String($0), isDirectory: true) })
                || components.last.map({ Self.skipsEntry(String($0), isDirectory: event.isDirectory) }) == true {
                continue
            }
            if event.isDirectory { return .fullRescan("directory change") }
            guard event.isFile else { return .fullRescan("non-file event") }
            let ext = (relative as NSString).pathExtension.lowercased()
            if Self.assetExtensions.contains(ext) {
                sawAssetChange = true
                continue
            }
            // Non-document files are absent from both the tree and the index.
            guard Self.supportedExtensions.contains(ext) else { continue }
            let exists = FileManager.default.fileExists(atPath: path)
            guard let url = known[relative] else {
                return .fullRescan(exists ? "new note" : "unknown note event")
            }
            if !exists { return .fullRescan("note removed or renamed away") }
            changed.insert(url)
        }
        // Above ~16 notes a rescan is cheaper than 16 backlink-map splices.
        if changed.count > 16 { return .fullRescan("large batch (\(changed.count) notes)") }
        if !changed.isEmpty { return .reindex(changed, hasAssets: sawAssetChange) }
        return sawAssetChange ? .assetChanged : .nothing
    }

    /// Re-index a single changed note in place — the targeted alternative to a
    /// full rescan. Refreshes its cached wikilink refs + tags, splices its old
    /// contributions out of the backlink/tag maps, and adds the new ones. The
    /// note's *name* can't have changed (renames classify as structural), so
    /// `noteByName` and the tree are untouched.
    private func reindexNote(_ url: URL) {
        // The indexed URL can still carry resource values from the previous read.
        let mtime = (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? .distantPast
        if let cached = linkCache[url], cached.mtime == mtime {
            if url == selection { reconcileOpenNote() }
            return   // duplicate/echoed event — content already indexed
        }
        let info = Self.extractLinkInfo(url)
        linkCache[url] = LinkCacheEntry(mtime: mtime, refs: info.refs, tags: info.tags)
        reindexedDuringBackground.insert(url)

        let name = (url.lastPathComponent as NSString).deletingPathExtension
        for (target, links) in backlinkMap {
            let kept = links.filter { $0.source != url }
            if kept.count != links.count { backlinkMap[target] = kept }
        }
        for (occurrence, ref) in info.refs.enumerated() {
            guard let dest = resolveLinkRef(ref, from: url), dest != url else { continue }
            backlinkMap[dest, default: []].append(
                Backlink(source: url, sourceName: name, context: ref.context, occurrence: occurrence))
        }

        var tags = tagsIndex
        for (tag, urls) in tags {
            let kept = urls.filter { $0 != url }
            if kept.count != urls.count { tags[tag] = kept.isEmpty ? nil : kept }
        }
        for tag in info.tags { tags[tag, default: []].append(url) }
        tagsIndex = tags

        if url == selection { reconcileOpenNote() }
    }

    // MARK: - File listing (tree + flat) + link index

    /// Perf log for the scan/index path. Follow live with:
    ///   log stream --level debug --predicate 'subsystem == "com.sriramb.folio"'
    private static let perfLog = Logger(subsystem: "com.sriramb.folio", category: "perf")

    /// Failures the user is told about (a beep) but that also deserve a trail.
    private static let log = Logger(subsystem: "com.sriramb.folio", category: "vault")

    func refresh() {
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        refreshGeneration &+= 1
        reindexedDuringBackground = []
        isScanning = false
        guard let root = vaultURL else { tree = []; files = []; git = .nonRepo; dirtyFolderPaths = []; return }
        let t0 = ContinuousClock.now
        git = source?.gitSnapshot() ?? GitRepoService.loadSnapshot(for: root)
        var flat: [MarkdownFile] = []
        tree = Self.scanTree(root, root: root, git: git, includeIgnoredFiles: includeIgnoredFiles, flat: &flat)
        files = flat.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
        adHocFiles.subtract(fileIDs)
        rebuildDirtyFolders(root: root)
        let tTree = ContinuousClock.now
        rebuildLinkIndex()
        let tIndex = ContinuousClock.now
        updateBacklinks()
        reconcileOpenNote()
        revision &+= 1

        let treeMs = (tTree - t0).ms, indexMs = (tIndex - tTree).ms
        let totalMs = (ContinuousClock.now - t0).ms
        if totalMs > 100 {
            Self.perfLog.notice("slow refresh: \(totalMs)ms (tree \(treeMs)ms, index \(indexMs)ms, \(self.files.count) files)")
        } else {
            Self.perfLog.debug("refresh: \(totalMs)ms (tree \(treeMs)ms, index \(indexMs)ms, \(self.files.count) files)")
        }
    }

    func gitStatus(for url: URL) -> GitFileStatus? {
        git.fileStatuses[relativePath(for: url)]
    }

    func folderHasChanges(_ dir: URL) -> Bool {
        dirtyFolderPaths.contains(dir.path)
    }

    /// Indexed files with uncommitted git changes, most-recently-modified first.
    var changedFiles: [MarkdownFile] {
        files.filter { git.fileStatuses[$0.relativePath] != nil }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// All indexed files sorted by modification date descending (newest first).
    var recentlyModifiedFiles: [MarkdownFile] {
        files.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func gitFileContent(for url: URL, revision: String) -> String? {
        let rel = relativePath(for: url)
        guard !rel.hasPrefix("/") else { return nil }
        return source?.fileContent(at: rel, gitRevision: revision)
    }

    private func rebuildDirtyFolders(root: URL) {
        var dirs: Set<String> = []
        for file in files where git.fileStatuses[file.relativePath] != nil {
            var cur = file.url.deletingLastPathComponent()
            while cur.path.hasPrefix(root.path), cur.path != root.path {
                if !dirs.insert(cur.path).inserted { break }
                cur = cur.deletingLastPathComponent()
            }
        }
        dirtyFolderPaths = dirs
    }

    /// Reconcile the open note with what's actually on disk, in **both**
    /// directions — this is the one place a note becomes missing, or stops being.
    ///
    /// Gone: keep the text on screen (it's the last version we read, more use than
    /// a blank pane) but drop the write target, which is what makes the note
    /// read-only everywhere — `loadedURL == nil` stands every save path down.
    /// The tab picks the state up through `isMissing(_:)`.
    ///
    /// Back again (a Put Back, a branch switch, a sync catching up, a wikilink
    /// that recreated it): re-adopt it from disk. Without this the note would look
    /// healthy — unstruck tab, Write enabled — while still holding no write
    /// target, so edits would land nowhere and vanish on the next tab switch.
    private func reconcileOpenNote() {
        guard let sel = selection else { return }
        if (loadedURL == nil || noteReadIssue != nil), openTabs.contains(sel) {
            readOpenNote(sel, fallback: content)
        } else {
            maybeReloadOpenNote()
        }
    }

    /// If the open note changed on disk, pull the new content in immediately.
    private func maybeReloadOpenNote() {
        guard let url = loadedURL else { return }
        do {
            let bytes = try Data(contentsOf: url)
            guard bytes != diskBytes else { return }
            acceptDisk(bytes, at: url, fallback: content)
            updateOutline()
        } catch {
            if Self.isFileMissing(error) {
                markMissing(url)
            } else {
                markUnreadable(.unreadable, fallback: content)
            }
        }
    }

    enum NoteReadIssue {
        case invalidUTF8, unreadable

        var message: String {
            switch self {
            case .invalidUTF8: "This file isn’t UTF-8. Folio can’t open it."
            case .unreadable: "Folio can’t read this file."
            }
        }
    }

    private static func isFileMissing(_ error: Error) -> Bool {
        guard let error = error as? CocoaError else { return false }
        return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    private func readOpenNote(_ url: URL, fallback: String) {
        do {
            acceptDisk(try Data(contentsOf: url), at: url, fallback: fallback)
            // A file can reappear after a scan missed it (don't promote ad-hoc ignored files).
            if !adHocFiles.contains(url) { fileIDs.insert(url) }
        } catch {
            if Self.isFileMissing(error) {
                if !content.utf8.elementsEqual(fallback.utf8) { content = fallback }
                markMissing(url)
            } else {
                markUnreadable(.unreadable, fallback: fallback)
            }
        }
        updateOutline()
    }

    private func acceptDisk(_ bytes: Data, at url: URL, fallback: String) {
        guard let text = Self.noteText(in: bytes) else {
            markUnreadable(.invalidUTF8, fallback: fallback)
            return
        }
        diskBytes = bytes
        loadedURL = url
        if noteReadIssue != nil { noteReadIssue = nil }
        if !content.utf8.elementsEqual(text.utf8) { content = text }
        cacheContent(text, for: url)
    }

    private func markUnreadable(_ issue: NoteReadIssue, fallback: String) {
        loadedURL = nil
        if noteReadIssue != issue { noteReadIssue = issue }
        if !content.utf8.elementsEqual(fallback.utf8) { content = fallback }
    }

    /// The open note's file is gone: keep showing the last text read and strike
    /// through the tab.
    private func markMissing(_ url: URL) {
        cacheContent(content, for: url)
        loadedURL = nil
        if noteReadIssue != nil { noteReadIssue = nil }
        fileIDs.remove(url)
    }

    func isMissing(_ url: URL) -> Bool {
        if fileIDs.contains(url) { return false }
        if adHocFiles.contains(url) { return !FileManager.default.fileExists(atPath: url.path) }
        return true
    }

    /// Whether `url` was opened directly (CLI/link) outside the indexed sidebar tree
    /// (e.g. a `.gitignore`d scratch report in `tmp/` or `debug/`).
    func isAdHocFile(_ url: URL) -> Bool {
        adHocFiles.contains(url) && !fileIDs.contains(url)
    }

    var isSelectionMissing: Bool { selection.map(isMissing) ?? false }

    nonisolated private static func scanTree(
        _ dir: URL,
        root: URL,
        git: GitRepoSnapshot,
        includeIgnoredFiles: Bool,
        flat: inout [MarkdownFile]
    ) -> [VaultNode] {
        let fm = FileManager.default
        // Foundation won't enumerate a symlink itself. Keep the vault's original
        // path in the index after listing the root through its resolved path.
        let listingURL = dir == root ? dir.resolvingSymlinksInPath() : dir
        guard let entries = try? fm.contentsOfDirectory(
            at: listingURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])
        else { return [] }

        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var nodes: [VaultNode] = []
        for entry in entries {
            let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            let isDir = vals?.isDirectory ?? false
            let url = dir.appendingPathComponent(entry.lastPathComponent, isDirectory: isDir)
            if Self.skipsEntry(url.lastPathComponent, isDirectory: isDir) { continue }
            if !includeIgnoredFiles, git.isGitRepo, url.path.hasPrefix(rootPrefix) {
                let rel = String(url.path.dropFirst(rootPrefix.count))
                if git.isIgnored(relativePath: rel, isDirectory: isDir) { continue }
            }
            if isDir {
                let children = scanTree(url, root: root, git: git, includeIgnoredFiles: includeIgnoredFiles, flat: &flat)
                if !children.isEmpty {
                    nodes.append(VaultNode(id: url, name: url.lastPathComponent,
                                           isDirectory: true, children: children))
                }
            } else if Self.supportedExtensions.contains(url.pathExtension.lowercased()) {
                let file = MarkdownFile(url: url, vaultRoot: root,
                                        modifiedAt: vals?.contentModificationDate ?? .distantPast)
                flat.append(file)
                nodes.append(VaultNode(id: url, name: file.name, isDirectory: false, children: nil))
            }
        }
        return nodes.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Incremental link index: only re-reads files whose modification date
    /// changed since last scan; unchanged files reuse cached wikilink refs.
    private func rebuildLinkIndex() {
        for f in files where Self.isMarkdown(f.url) {
            let mtime = (try? f.url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            if let cached = linkCache[f.url], cached.mtime == mtime { continue }
            let info = Self.extractLinkInfo(f.url)
            linkCache[f.url] = LinkCacheEntry(mtime: mtime, refs: info.refs, tags: info.tags)
        }
        linkCache = linkCache.filter { fileIDs.contains($0.key) }   // drop deleted files
        applyLinkIndexFromCache()
    }

    private func applyLinkIndexFromCache() {
        noteByName = [:]
        backlinkMap = [:]
        for f in files where Self.isMarkdown(f.url) { noteByName[f.name.lowercased(), default: []].append(f.url) }

        var tags: [String: [URL]] = [:]
        for f in files where Self.isMarkdown(f.url) {
            guard let entry = linkCache[f.url] else { continue }
            for (occurrence, ref) in entry.refs.enumerated() {
                guard let dest = resolveLinkRef(ref, from: f.url), dest != f.url else { continue }
                backlinkMap[dest, default: []].append(
                    Backlink(source: f.url, sourceName: f.name, context: ref.context, occurrence: occurrence))
            }
            for tag in entry.tags { tags[tag, default: []].append(f.url) }
        }
        tagsIndex = tags
    }

    private func resolveLinkRef(_ ref: LinkRef, from source: URL) -> URL? {
        switch ref.kind {
        case .wikilink:
            return resolve(ref.target)
        case .localPath:
            let (rawPath, _) = DocumentLinkRouter.splitFragment(ref.target)
            guard !rawPath.isEmpty,
                  !rawPath.contains("://"),
                  let dest = Self.localDestination(rawPath, from: source, root: vaultURL),
                  !dest.isDirectory else { return nil }
            let canonical = dest.url.standardizedFileURL
            if fileIDs.contains(canonical) { return canonical }
            // Match symlink-aliased vault root if needed
            let real = VaultRef(canonical).path
            return files.first(where: { VaultRef($0.url).path == real })?.url
        }
    }

    nonisolated private static func extractLinkInfo(_ url: URL) -> (refs: [LinkRef], tags: [String]) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], []) }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let excluded = CodeRanges(text).excluded
        var refs: [LinkRef] = []

        // 1. YAML frontmatter `related:` entries
        for rel in Frontmatter.relatedPaths(in: text) {
            refs.append(LinkRef(kind: .localPath, target: rel, context: "related: \(rel)"))
        }

        // 2. Standard relative Markdown links `[text](path.md)` (outside code/frontmatter)
        Self.mdLinkRegex.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m, !CodeRanges.overlaps(m.range, excluded) else { return }
            let target = ns.substring(with: m.range(at: 1))
            guard !target.hasPrefix("#"), !target.contains("://") else { return }
            refs.append(LinkRef(
                kind: .localPath,
                target: target,
                context: ns.substring(with: ns.lineRange(for: m.range))
                    .trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        // 3. Passive `[[wikilinks]]` (outside code/frontmatter)
        Self.wikiRegex.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m, !CodeRanges.overlaps(m.range, excluded) else { return }
            refs.append(LinkRef(
                kind: .wikilink,
                target: ns.substring(with: m.range(at: 1)),
                context: ns.substring(with: ns.lineRange(for: m.range))
                    .trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return (refs, Array(Self.indexedTags(in: text)))
    }

    nonisolated static func indexedTags(in text: String) -> Set<String> {
        let ns = text as NSString
        let syntax = CodeRanges(text)
        let excluded = syntax.excluded
        let full = NSRange(location: 0, length: ns.length)
        var tags = Set<String>()
        TagSyntax.regex.enumerateMatches(in: text, range: full) { match, _, _ in
            guard let match, !CodeRanges.overlaps(match.range, excluded) else { return }
            tags.insert(ns.substring(with: match.range(at: 1)))
        }
        if let frontmatter = syntax.frontmatter {
            let yaml = ns.substring(with: frontmatter).replacingOccurrences(of: "\r\n", with: "\n")
            tags.formUnion(Frontmatter.tags(in: yaml))
        }
        return tags
    }

    // MARK: - Link resolution

    private func normalizeTarget(_ s: String) -> String {
        var t = s
        if let bar = t.firstIndex(of: "|") { t = String(t[..<bar]) }
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Resolve a wikilink target (basename, path, or with alias/heading) to a file.
    func resolve(_ target: String) -> URL? {
        Self.resolve(normalized: normalizeTarget(target), root: vaultURL, noteByName: noteByName)
    }

    nonisolated private static func resolve(normalized base: String, root: URL?,
                                            noteByName: [String: [URL]]) -> URL? {
        guard !base.isEmpty else { return nil }
        let ext = markdownExtension(of: base)
        if let path = wikiPath(base, root: root) { return path }
        let name = (base as NSString).lastPathComponent
        let key = ext == nil ? name : (name as NSString).deletingPathExtension
        let matches = noteByName[key.lowercased()] ?? []
        if let ext {
            return matches.first { $0.pathExtension.lowercased() == ext.lowercased() }
        }
        return matches.first
    }

    nonisolated private static func wikiPath(_ base: String, root: URL?) -> URL? {
        guard base.contains("/"), let root else { return nil }
        let paths = markdownExtension(of: base) == nil
            ? preferredMarkdownExtensions.map { base + "." + $0 } : [base]
        for path in paths {
            let candidate = root.appendingPathComponent(path).standardizedFileURL
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
               !isDirectory.boolValue { return candidate }
        }
        return nil
    }

    // MARK: - Open / edit / save

    /// Open a note. Tab behavior (the Obsidian model):
    ///  - already open in a tab → just activate that tab (never a duplicate);
    ///  - `inNewTab` set, or nothing open yet → append a new tab;
    ///  - otherwise → replace the *active* tab's URL in place, so a stream of opens
    ///    leaves one tab trail instead of one tab per file.
    ///
    /// An **open tab whose file has gone missing stays selectable** — clicking it
    /// used to be a silent no-op, which read as the app being broken. It opens
    /// read-only on the last text we read; see `isMissing(_:)`.
    func select(_ id: MarkdownFile.ID?, inNewTab: Bool = false) {
        // Ignore nil/folder/duplicate selections so a folder click never blanks
        // the open note (folders toggle expansion in the explorer instead).
        guard let id, id != selection,
              fileIDs.contains(id) || adHocFiles.contains(id) || openTabs.contains(id) else { return }

        // History: record where we're leaving from (unless this *is* a replay), and
        // clear the forward stack — a fresh navigation forks the timeline.
        if !isNavigatingHistory, let prev = selection {
            backStack.append(prev)
            if backStack.count > historyCap { backStack.removeFirst(backStack.count - historyCap) }
            forwardStack.removeAll()
        }

        // Tab placement.
        lastTabReplacement = nil
        if openTabs.firstIndex(of: id) == nil {
            if inNewTab || openTabs.isEmpty {
                openTabs.append(id)
            } else if let active = selection, let idx = openTabs.firstIndex(of: active) {
                openTabs[idx] = id                          // replace active tab in place
                lastTabReplacement = (evicted: active, by: id)
            } else {
                openTabs.append(id)                         // no active tab → append
            }
        }

        let t0 = ContinuousClock.now
        selection = id
        // The *read* decides whether this note is missing, not the index: a
        // deletion the watcher hasn't delivered yet still has the note in `files`,
        // and trusting that would blank the pane, overwrite the cached text with
        // "" and take a write target on a file that no longer exists.
        readOpenNote(id, fallback: lastKnownContent[id] ?? "")
        noteOpened(id)
        updateBacklinks()
        updateHistoryFlags()
        persistSession()
        Self.perfLog.debug("select: \((ContinuousClock.now - t0).ms)ms (\(self.content.count) chars)")
    }

    /// The most recent in-place tab replacement (single-click navigation evicting
    /// the previous note from the active tab). Lets a *double*-click undo it: the
    /// second click arrives after the first already replaced the tab, and
    /// `openInOwnTab` uses this to give the evicted note its tab back.
    private var lastTabReplacement: (evicted: URL, by: URL)?

    /// Sidebar double-click: "keep both". The first click of the double already
    /// navigated the current tab here (evicting what was being read); restore the
    /// evicted note to its tab and give this note its own tab beside it — VS Code's
    /// double-click-to-keep-open, adapted to our navigate-in-current-tab model.
    /// If nothing was evicted (note was already in a tab), this is a no-op.
    func openInOwnTab(_ id: URL) {
        guard let swap = lastTabReplacement, swap.by == id,
              selection == id,
              let idx = openTabs.firstIndex(of: id),
              !openTabs.contains(swap.evicted),
              files.contains(where: { $0.id == swap.evicted })
        else { select(id, inNewTab: true); return }   // covers "not open at all" too
        openTabs[idx] = swap.evicted            // the note being read keeps its tab…
        openTabs.insert(id, at: idx + 1)        // …and the new note gets its own
        lastTabReplacement = nil
        persistSession()
    }

    /// Record a note as most-recently-opened (deduped, capped, persisted per vault).
    private func noteOpened(_ url: URL) {
        recentFiles.removeAll { $0 == url }
        recentFiles.insert(url, at: 0)
        if recentFiles.count > 50 { recentFiles.removeLast(recentFiles.count - 50) }
        persistRecents()
    }

    private func updateHistoryFlags() {
        if canGoBack != !backStack.isEmpty { canGoBack = !backStack.isEmpty }
        if canGoForward != !forwardStack.isEmpty { canGoForward = !forwardStack.isEmpty }
    }

    /// Go back to the previous note, pushing the current one onto forward. Skips
    /// entries whose file has since been deleted; navigates in the current tab.
    func goBack() {
        guard let target = popExistingURL(&backStack) else { updateHistoryFlags(); return }
        if let cur = selection {
            forwardStack.append(cur)
            if forwardStack.count > historyCap { forwardStack.removeFirst(forwardStack.count - historyCap) }
        }
        navigateHistory(to: target)
    }

    /// Replay a forward step (undo a goBack), pushing the current note onto back.
    func goForward() {
        guard let target = popExistingURL(&forwardStack) else { updateHistoryFlags(); return }
        if let cur = selection {
            backStack.append(cur)
            if backStack.count > historyCap { backStack.removeFirst(backStack.count - historyCap) }
        }
        navigateHistory(to: target)
    }

    /// Pop the most recent entry that still points at an existing note (and isn't
    /// the current selection), discarding stale ones along the way.
    private func popExistingURL(_ stack: inout [URL]) -> URL? {
        while let url = stack.popLast() {
            if url != selection, files.contains(where: { $0.id == url }),
               FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func navigateHistory(to url: URL) {
        isNavigatingHistory = true
        select(url)                 // won't touch the stacks while the flag is set
        isNavigatingHistory = false
        updateHistoryFlags()
    }

    /// Open a wikilink target if it resolves. Folio is read-only, so unresolved
    /// wikilinks beep rather than creating files on disk.
    func openWikilink(_ target: String, heading: String? = nil, inNewTab: Bool = false) {
        let base = normalizeTarget(target)
        if base.isEmpty {
            if heading != nil { requestHeading(heading) }
            return
        }
        scrollRequest = nil
        if let dest = resolve(target) {
            if selectResolved(dest, inNewTab: inNewTab) { requestHeading(heading) }
            return
        }
        beep()
    }

    // MARK: - External open (Finder / CLI / folio:// deep links)

    /// Parsed `folio://open?vault=…&file=…` link. Pure value (no filesystem
    /// access) so the parse step is trivially testable in isolation; the caller
    /// resolves the paths against the running vault.
    struct FolioLink: Equatable {
        var vault: String?   // absolute directory path, percent-decoded
        var file: String?    // vault-relative when `vault` is set, else absolute
    }

    /// Parse a `folio://open?…` URL. Returns nil for anything else. `URLComponents`
    /// percent-decodes the query values for us, so a link built by `folioLink(for:)`
    /// round-trips (spaces, "#", "&" in note names survive).
    static func parseFolioLink(_ url: URL) -> FolioLink? {
        // Scheme and host compare case-insensitively (RFC 3986 — "FOLIO://OPEN"
        // is the same link).
        guard url.scheme?.lowercased() == "folio",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.host?.lowercased() == "open" else { return nil }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            let v = items.first { $0.name == name }?.value
            return (v?.isEmpty ?? true) ? nil : v
        }
        return FolioLink(vault: value("vault"), file: value("file"))
    }

    /// Single funnel for URLs arriving from outside the app (the delegate's
    /// `application(_:open:)`): file URLs from Finder / `open -a Folio x.md`, and
    /// `folio://` deep links. Paths are standardized before any vault-prefix check
    /// so a crafted link with `..` can't masquerade as living inside a vault.
    func handleExternal(urls: [URL]) {
        for url in urls {
            if url.isFileURL { openExternalFile(url) }
            else if url.scheme?.lowercased() == "folio" { openFolioLink(url) }
            else { beep() }
        }
    }

    private func openFolioLink(_ url: URL) {
        guard let link = Self.parseFolioLink(url) else { beep(); return }
        // A vault-qualified link fully specifies where the note lives: switch to
        // that vault first (only if it still exists), then select the file — the
        // link *is* the navigation, so it lands in the current tab, not a new one.
        if let vaultPath = link.vault {
            let target = URL(fileURLWithPath: vaultPath).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
                  isDir.boolValue else { beep(); return }
            if target.path != vaultURL?.standardizedFileURL.path { setVault(target) }
            if let file = link.file {   // vault-only links (no file) just open the vault
                let fileURL = target.appendingPathComponent(file).standardizedFileURL
                if !selectResolved(fileURL) { beep() }
            }
            return
        }
        // No vault → `file` is expected to be an absolute path (same as a file URL).
        if let file = link.file { openExternalFile(URL(fileURLWithPath: file)) } else { beep() }
    }

    /// Open a Markdown file identified by an absolute URL, finding it a vault to
    /// live in. Folio can't render a rootless note, so the tiers below reuse an
    /// open/known vault when the file sits inside one, and otherwise fall back to
    /// treating the file's *parent directory* as a throwaway vault — which is what
    /// makes "open any project doc in Folio" just work.
    private func openExternalFile(_ url: URL) {
        let url = url.standardizedFileURL
        guard Self.supportedExtensions.contains(url.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: url.path) else { beep(); return }
        // Compare through resolved symlinks: a vault opened via a symlinked path
        // (e.g. ~/Projects/vapi/dev → vapi-ops) must still claim a file addressed
        // by its real path, and vice versa — otherwise we'd fall through to tier 3
        // and open a duplicate vault for the same folder.
        let resolved = VaultRef(url).path

        // 1. Already inside the current vault → just select it.
        if let root = vaultURL, VaultRef(root).contains(resolved) {
            if !selectResolved(url) { beep() }
            return
        }
        // 2. Inside a recent vault → switch to the deepest match, then select.
        if let host = VaultResolver.deepestVault(containing: url, among: recentVaults) {
            setVault(host)
            if !selectResolved(url) { beep() }
            return
        }
        // 3. No known vault contains it → open its parent directory as the vault.
        setVault(url.deletingLastPathComponent())
        if !selectResolved(url) { beep() }
    }

    /// Select a note that may be addressed by a different alias of its path than
    /// the vault index uses (symlinked vault vs. real path). Exact match first,
    /// then a resolved-path match against the indexed files.
    ///
    /// Defaults to a **new tab**: an external open (Finder, CLI, deep link) is an
    /// additive act — it must never evict the note the user is reading. In-document
    /// links pass `inNewTab: false` (following a link *is* the navigation, same as
    /// wikilinks). Already-open notes activate their tab either way (no duplicate).
    @discardableResult
    private func selectResolved(_ url: URL, inNewTab: Bool = true) -> Bool {
        let candidate = vaultURL.map { rebasedToVaultRoot(url, root: $0) } ?? url.standardizedFileURL
        if files.contains(where: { $0.id == candidate }) { select(candidate, inNewTab: inNewTab); return true }
        let resolved = VaultRef(candidate).path
        if let match = files.first(where: { VaultRef($0.id).path == resolved }) {
            select(match.id, inNewTab: inNewTab); return true
        }
        // Check already-open tabs (e.g. fast-restored before background scan landed)
        if let existingTab = openTabs.first(where: { VaultRef($0).path == resolved }) {
            select(existingTab, inNewTab: inNewTab); return true
        }
        // On-demand open for a gitignored or hidden Markdown/HTML file inside
        // the repo (e.g. `folio tmp/review/report.md` or `.claude/plan.md`).
        if Self.supportedExtensions.contains(candidate.pathExtension.lowercased()),
           FileManager.default.fileExists(atPath: candidate.path) {
            adHocFiles.insert(candidate)
            select(candidate, inNewTab: inNewTab)
            return true
        }
        return false
    }

    func openLocalLink(_ raw: String, inNewTab: Bool = false) {
        let link = DocumentLinkRouter.splitFragment(raw)
        let decoded = link.path
        if decoded.isEmpty {
            if link.heading == nil { beep() } else { requestHeading(link.heading) }
            return
        }
        guard let (candidate, isDirectory) = Self.localDestination(decoded, from: selection, root: vaultURL)
        else { beep(); return }
        if isDirectory {
            if isInsideVault(candidate), treeContains(candidate) {
                sidebarRevealRequest = candidate
            }
            return
        }
        if Self.supportedExtensions.contains(candidate.pathExtension.lowercased()) {
            scrollRequest = nil
            if selectResolved(candidate, inNewTab: inNewTab) {
                requestHeading(link.heading)
            } else {
                openExternalFile(candidate)
                if selection?.resolvingSymlinksInPath() == candidate.resolvingSymlinksInPath() {
                    requestHeading(link.heading)
                }
            }
            return
        }
        #if os(macOS)
        NSWorkspace.shared.open(candidate)
        #endif
    }

    nonisolated private static func localDestination(_ path: String, from file: URL?, root: URL?)
        -> (url: URL, isDirectory: Bool)? {
        let candidates: [URL]
        if path.hasPrefix("/") {
            candidates = [URL(fileURLWithPath: path)]
        } else {
            candidates = [file?.deletingLastPathComponent(), root].compactMap { $0?.appendingPathComponent(path) }
        }
        for candidate in candidates.map(\.standardizedFileURL) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                return (candidate, isDirectory.boolValue)
            }
        }
        return nil
    }

    private func requestHeading(_ heading: String?) {
        guard let heading, !heading.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selection != nil else { return }
        scrollRequest = DocumentLinkRouter.headingAnchor(heading, in: content)
    }

    private func isInsideVault(_ url: URL) -> Bool {
        guard let root = vaultURL else { return false }
        return url.resolvingSymlinksInPath().path
            .hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path + "/")
    }

    /// Whether the explorer actually shows this directory (folders with no
    /// Markdown descendants are pruned from the tree — nothing to reveal).
    private func treeContains(_ dir: URL) -> Bool {
        func walk(_ nodes: [VaultNode]) -> Bool {
            for n in nodes where n.isDirectory {
                if n.id.path == dir.path { return true }
                if dir.path.hasPrefix(n.id.path + "/"), let c = n.children { return walk(c) }
            }
            return false
        }
        return walk(tree)
    }

    /// Build a `folio://open?vault=…&file=…` deep link for a note — the string an
    /// agent or another app pastes to jump straight here. Values are percent-encoded
    /// by `URLComponents` and round-trip through `parseFolioLink`.
    func folioLink(for url: URL) -> String {
        var comps = URLComponents()
        comps.scheme = "folio"
        comps.host = "open"
        var items: [URLQueryItem] = []
        if let root = vaultURL { items.append(URLQueryItem(name: "vault", value: root.path)) }
        items.append(URLQueryItem(name: "file", value: relativePath(for: url)))
        comps.queryItems = items
        return comps.string ?? ""
    }

    private func beep() {
        #if os(macOS)
        NSSound.beep()
        #endif
    }

    nonisolated static func outlineItems(in content: String) -> [OutlineItem] {
        var ordinals: [String: Int] = [:]
        return MarkdownHTMLRenderer.headings(in: content).map { heading in
            let ordinal = ordinals[heading.title, default: 0]
            ordinals[heading.title] = ordinal + 1
            return OutlineItem(id: OutlineItem.ID(title: heading.title, ordinal: ordinal),
                               level: heading.level, title: heading.title, charIndex: heading.anchor)
        }
    }

    private func updateOutline() {
        let items = Self.outlineItems(in: content)
        if outline != items { outline = items }
    }

    private func updateBacklinks() {
        backlinks = selection.flatMap { backlinkMap[$0] } ?? []
    }

    private func cacheContent(_ text: String, for url: URL) {
        if lastViewedSnapshot[url] == nil {
            lastViewedSnapshot[url] = text
        }
        lastKnownContent[url] = text
        contentCacheTick += 1
        contentCacheOrder[url] = contentCacheTick
    }

    /// Baseline content for rendered inline diff mode.
    func baselineContent(for url: URL, mode: DiffBaseline) -> String? {
        switch mode {
        case .head:
            return gitFileContent(for: url, revision: "HEAD")
        case .lastCommit:
            guard let root = vaultURL,
                  let prev = GitRepoService.previousFileCommit(for: relativePath(for: url), in: root)
            else { return nil }
            return gitFileContent(for: url, revision: prev.hash)
        case .lastViewed:
            return lastViewedSnapshot[url]
        }
    }

    /// Short description of the previous commit that touched `url` (for the diff bar).
    func previousCommitLabel(for url: URL) -> String? {
        guard let root = vaultURL,
              let prev = GitRepoService.previousFileCommit(for: relativePath(for: url), in: root)
        else { return nil }
        let shortHash = String(prev.hash.prefix(7))
        return prev.subject.isEmpty ? "\(shortHash) · \(prev.date)" : "\(prev.date) · \(prev.subject)"
    }

    /// Mark the current version of `url` as seen (resets the "vs. Last Viewed" baseline).
    func markViewedSnapshot(for url: URL) {
        lastViewedSnapshot[url] = content
    }

    /// Keep the open tabs' snapshots plus the last few notes read; drop the rest.
    private func pruneContentCache() {
        guard lastKnownContent.count > openTabs.count + contentCacheSlack else { return }
        let newest = contentCacheOrder.sorted { $0.value > $1.value }.prefix(contentCacheSlack).map(\.key)
        let keep = Set(openTabs).union(newest)
        lastKnownContent = lastKnownContent.filter { keep.contains($0.key) }
        lastViewedSnapshot = lastViewedSnapshot.filter { keep.contains($0.key) }
        contentCacheOrder = contentCacheOrder.filter { keep.contains($0.key) }
    }

    private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    private static func noteText(in bytes: Data) -> String? {
        let payload = bytes.starts(with: utf8BOM) ? bytes.dropFirst(utf8BOM.count) : bytes[...]
        return String(validating: payload, as: UTF8.self)
    }
}

private extension Duration {
    /// Whole milliseconds, for perf log lines.
    var ms: Int { Int(components.seconds * 1000) + Int(components.attoseconds / 1_000_000_000_000_000) }
}
