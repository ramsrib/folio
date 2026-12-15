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
    /// `files` as a set. The tab bar asks "is this note still on disk?" once per
    /// open tab on every render, which a linear scan of a few thousand files
    /// would answer far too slowly.
    private var fileIDs: Set<URL> = []
    @Published var selection: MarkdownFile.ID?
    @Published var content: String = ""
    @Published private(set) var savedAt: Date?
    @Published var fileOperationMessage: String?
    @Published private(set) var noteReadIssue: NoteReadIssue?
    @Published private(set) var outline: [OutlineItem] = []
    @Published private(set) var backlinks: [Backlink] = []
    @Published var scrollRequest: Int?   // character offset for the editor to scroll to
    @Published private(set) var openTabs: [URL] = []   // open notes, in tab order
    @Published private(set) var recentVaults: [URL] = []
    /// Most-recently-opened notes for this vault, most-recent-first, deduped. Feeds
    /// the quick switcher's recency ranking + empty-state list.
    @Published private(set) var recentFiles: [URL] = []
    /// Back/forward navigation availability (drives the toolbar chevrons + menu).
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// Bumped on every `refresh()` (external change, rename, create, delete) so
    /// views that show derived-from-disk data (e.g. the open search palette) know
    /// to recompute even when the file *count* didn't change.
    @Published private(set) var revision = 0
    /// A folder the sidebar should reveal (expand + scroll to) — set when a
    /// Markdown link points at a directory inside the vault. Consumed (nilled)
    /// by ContentView after the reveal.
    @Published var sidebarRevealRequest: URL?
    /// Set by create actions so the next selection opens in edit mode (navigation
    /// otherwise opens in reading mode). Consumed by the view on selection change.
    var openInEditMode = false

    var allNoteNames: [String] { files.map(\.name) }

    private let vaultPathKey = "folio.vaultPath"
    private let bookmarkKey = "folio.vaultBookmark"   // iOS: security-scoped bookmark
    private let tabsKey = "folio.tabsByVault"      // [vaultPath: [filePath]]
    private let activeKey = "folio.activeByVault"  // [vaultPath: filePath]
    private let recentKey = "folio.recentVaults"   // [vaultPath]
    private let recentFilesKey = "folio.recentsByVault"  // [vaultPath: [filePath]]
    /// Static so the router can ask the same question before a store exists
    /// (`VaultResolver.fileTarget`) — one definition of "a note Folio can open".
    static let mdExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    /// Dependency/build directories never worth scanning (so pointing a vault at a
    /// code project doesn't crawl node_modules and index package READMEs). Hidden
    /// dirs (.git, .build, .next, .venv, …) are already skipped via skipsHiddenFiles.
    private let ignoredDirs: Set<String> = [
        "node_modules", "vendor", "Pods", "bower_components", "__pycache__",
        "venv", "build", "dist", "out", "target", "DerivedData", "coverage",
    ]
    private var loadedURL: URL?
    private var diskContent = ""
    private var diskBytes = Data()   // exact bytes last read or written, including a BOM
    private var hasUnsavedEdits: Bool {
        loadedURL != nil && noteReadIssue == nil && !content.utf8.elementsEqual(diskContent.utf8)
    }
    /// The last text read for each note, so one that disappears from disk stays
    /// readable instead of blanking. Kept for every open tab — that's the
    /// guarantee: a tab you have read stays readable when its file dies — plus the
    /// few most recently read notes beyond those, so a tab that briefly leaves the
    /// strip and comes back (a sidebar double-click replaces then restores it)
    /// doesn't lose its text.
    private var lastKnownContent: [URL: String] = [:]
    private var contentCacheOrder: [URL] = []   // read order, oldest first
    private let contentCacheSlack = 8           // entries kept beyond the open tabs
    private var saveTask: Task<Void, Never>?
    #if canImport(UIKit) && !targetEnvironment(macCatalyst)
    private var scopedVaultURL: URL?
    #endif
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
    private typealias LinkRef = (inner: String, context: String)
    private var linkCache: [URL: (mtime: Date, refs: [LinkRef], tags: [String])] = [:]  // mtime-keyed cache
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

    private static let wikiRegex = try! NSRegularExpression(pattern: "\\[\\[([^\\]]+)\\]\\]")
    private static let headingRegex = try! NSRegularExpression(
        pattern: "^(#{1,6})\\s+(.+)$", options: [.anchorsMatchLines])

    /// - Parameter vault: the vault this window holds. `nil` means "whatever was
    ///   last open" — the launch case, and what a plain ⌘N gets.
    /// The vault this store was created for, loaded by `start()`.
    private let requestedVault: URL?

    /// Deliberately cheap. Scanning a vault here would mutate `@Published` state
    /// while SwiftUI is constructing the window's `StateObject`, which re-enters
    /// the update cycle and hangs before the window ever appears — the store used
    /// to be built by the `App`, where nothing was watching yet.
    /// - Parameter vault: the vault this window holds. `nil` means "whatever was
    ///   last open" — the launch case, and what a plain ⌘N gets.
    init(vault: URL? = nil) {
        requestedVault = vault
        recentVaults = (UserDefaults.standard.array(forKey: recentKey) as? [String] ?? [])
            .map { URL(fileURLWithPath: $0) }
    }

    #if canImport(UIKit) && !targetEnvironment(macCatalyst)
    deinit { scopedVaultURL?.stopAccessingSecurityScopedResource() }
    #endif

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
    func setVault(_ url: URL, persistBookmark: Bool = true) -> Bool {
        guard flushSave() else { return false }
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        // Acquire the new scope before reading from it, and finish saving the
        // old vault before giving its scope back.
        if url.startAccessingSecurityScopedResource() {
            scopedVaultURL?.stopAccessingSecurityScopedResource()
            scopedVaultURL = url
        } else if scopedVaultURL?.path != url.path {
            scopedVaultURL?.stopAccessingSecurityScopedResource()
            scopedVaultURL = nil
        }
        #endif
        let previous = vaultURL
        if let previous { VaultSession.closed(VaultRef(previous)) }
        vaultURL = url
        VaultSession.opened(VaultRef(url))
        UserDefaults.standard.set(url.path, forKey: vaultPathKey)
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        // iOS: persist a security-scoped bookmark so we can reopen the (often
        // iCloud Drive) folder across launches without re-prompting.
        if persistBookmark {
            do {
                let data = try (scopedVaultURL ?? url).bookmarkData()
                UserDefaults.standard.set(data, forKey: bookmarkKey)
            } catch {
                if let previous, previous.path != url.path {
                    UserDefaults.standard.removeObject(forKey: bookmarkKey)
                }
                reportFileOperation("Folio couldn’t remember the vault “\(url.lastPathComponent)”.", at: url, error: error)
            }
        }
        #endif
        addRecent(url)
        selection = nil; content = ""; loadedURL = nil; noteReadIssue = nil
        lastKnownContent = [:]; contentCacheOrder = []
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
        UserDefaults.standard.set(recentVaults.map(\.path), forKey: recentKey)
    }

    func clearRecentVaults() {
        recentVaults = []
        UserDefaults.standard.removeObject(forKey: recentKey)
    }

    private func restoreVault() {
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        // iOS: resolve the security-scoped bookmark and begin access before reading.
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return }
        setVault(url, persistBookmark: stale)
        #else
        guard let path = UserDefaults.standard.string(forKey: vaultPathKey) else { return }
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
        let byPath = Dictionary(files.map { ($0.id.path, $0.id) }, uniquingKeysWith: { a, _ in a })
        let savedTabs = (UserDefaults.standard.dictionary(forKey: tabsKey) as? [String: [String]])?[root.path] ?? []
        openTabs = savedTabs.compactMap { byPath[$0] }
        // Restore recency (drop entries whose file no longer exists) so the quick
        // switcher's empty-state list survives relaunches.
        let savedRecents = (UserDefaults.standard.dictionary(forKey: recentFilesKey) as? [String: [String]])?[root.path] ?? []
        recentFiles = savedRecents.compactMap { byPath[$0] }
        let activePath = (UserDefaults.standard.dictionary(forKey: activeKey) as? [String: String])?[root.path]
        if let activePath, let active = byPath[activePath] {
            select(active)
        } else if let first = openTabs.first {
            select(first)
        }
    }

    private func persistSession() {
        pruneContentCache()
        guard let root = vaultURL else { return }
        var tabs = UserDefaults.standard.dictionary(forKey: tabsKey) as? [String: [String]] ?? [:]
        tabs[root.path] = openTabs.map(\.path)
        UserDefaults.standard.set(tabs, forKey: tabsKey)
        var active = UserDefaults.standard.dictionary(forKey: activeKey) as? [String: String] ?? [:]
        active[root.path] = selection?.path
        UserDefaults.standard.set(active, forKey: activeKey)
    }

    private func persistRecents() {
        guard let root = vaultURL else { return }
        var all = UserDefaults.standard.dictionary(forKey: recentFilesKey) as? [String: [String]] ?? [:]
        all[root.path] = recentFiles.map(\.path)
        UserDefaults.standard.set(all, forKey: recentFilesKey)
    }

    /// Close a tab; if it was active, activate a neighbor (or clear if last).
    func closeTab(_ url: URL) {
        guard let idx = openTabs.firstIndex(of: url) else { return }
        let wasActive = selection == url
        if wasActive, !flushSave() { return }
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
        if closedActive, !flushSave() { return }
        recentlyClosed.append(contentsOf: openTabs[(idx + 1)...]); trimClosed()
        openTabs.removeSubrange((idx + 1)...)
        if closedActive { select(url) } else { persistSession() }
    }

    func closeOtherTabs(keeping url: URL) {
        if selection != url, !flushSave() { return }
        recentlyClosed.append(contentsOf: openTabs.filter { $0 != url }); trimClosed()
        openTabs = openTabs.contains(url) ? [url] : []
        if selection != url { select(url) } else { persistSession() }
    }

    func closeAllTabs() {
        guard flushSave() else { return }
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
        watcher = nil
        guard let root = vaultURL else { return }
        watcher = VaultWatcher(path: root.path) { [weak self] in self?.enqueueWatcherEvents($0) }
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
            if Task.isCancelled { return }
            self?.drainWatcherEvents()
        }
    }

    private func drainWatcherEvents() {
        let events = pendingEvents
        pendingEvents = []
        guard !events.isEmpty else { return }

        switch classify(events) {
        case .nothing:
            break   // e.g. only attachment/tmp-file churn — the index doesn't care
        case .fullRescan(let reason):
            Self.perfLog.debug("watcher: \(events.count) events → full rescan (\(reason))")
            refresh()
        case .reindex(let urls):
            let t0 = ContinuousClock.now
            for url in urls { reindexNote(url) }
            updateBacklinks()
            revision &+= 1
            Self.perfLog.debug("watcher: reindexed \(urls.count) note(s) in \((ContinuousClock.now - t0).ms)ms")
        }
    }

    private enum WatcherAction {
        case nothing
        case reindex(Set<URL>)
        case fullRescan(String)
    }

    /// Decide whether a burst of events can be handled by patching individual
    /// notes. Conservative: anything that might change the *set* of notes —
    /// directory events, coalescing overflow, a note appearing or disappearing
    /// (creates, deletes, and the rename half we can't pair) — falls back to a
    /// full rescan. Content-only changes to known notes are patched in place.
    private func classify(_ events: [VaultEvent]) -> WatcherAction {
        var changed: Set<URL> = []
        let known = Set(files.map(\.id.path))
        for e in events {
            if e.isStructural { return .fullRescan("structural change") }
            guard e.isFile else { return .fullRescan("non-file event") }
            let url = URL(fileURLWithPath: e.path)
            // Non-note files (attachments, .tmp) don't participate in the tree
            // or the index — ignore them entirely.
            guard Self.mdExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let exists = FileManager.default.fileExists(atPath: e.path)
            if !known.contains(url.path) { return .fullRescan(exists ? "new note" : "unknown note event") }
            if !exists { return .fullRescan("note removed or renamed away") }
            changed.insert(url)
        }
        // Above ~16 notes a rescan is cheaper than 16 backlink-map splices.
        if changed.count > 16 { return .fullRescan("large batch (\(changed.count) notes)") }
        return changed.isEmpty ? .nothing : .reindex(changed)
    }

    /// Re-index a single changed note in place — the targeted alternative to a
    /// full rescan. Refreshes its cached wikilink refs + tags, splices its old
    /// contributions out of the backlink/tag maps, and adds the new ones. The
    /// note's *name* can't have changed (renames classify as structural), so
    /// `noteByName` and the tree are untouched.
    private func reindexNote(_ url: URL) {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? .distantPast
        if let cached = linkCache[url], cached.mtime == mtime {
            if url == selection { reconcileOpenNote() }
            return   // duplicate/echoed event — content already indexed
        }
        let info = extractInfo(url)
        linkCache[url] = (mtime, info.refs, info.tags)

        let name = (url.lastPathComponent as NSString).deletingPathExtension
        for (target, links) in backlinkMap {
            let kept = links.filter { $0.source != url }
            if kept.count != links.count { backlinkMap[target] = kept }
        }
        for ref in info.refs where resolve(ref.inner) != nil {
            backlinkMap[resolve(ref.inner)!, default: []].append(
                Backlink(source: url, sourceName: name, context: ref.context))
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
        guard let root = vaultURL else { tree = []; files = []; return }
        let t0 = ContinuousClock.now
        var flat: [MarkdownFile] = []
        tree = buildTree(root, root: root, flat: &flat)
        files = flat.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
        let tTree = ContinuousClock.now
        rebuildLinkIndex()
        let tIndex = ContinuousClock.now
        updateBacklinks()
        reconcileOpenNote()
        revision &+= 1

        let treeMs = (tTree - t0).ms, indexMs = (tIndex - tTree).ms
        let totalMs = (ContinuousClock.now - t0).ms
        // Always visible at debug level; escalates when a refresh is slow enough
        // to matter (this all runs on the main thread today).
        if totalMs > 100 {
            Self.perfLog.notice("slow refresh: \(totalMs)ms (tree \(treeMs)ms, index \(indexMs)ms, \(self.files.count) files)")
        } else {
            Self.perfLog.debug("refresh: \(totalMs)ms (tree \(treeMs)ms, index \(indexMs)ms, \(self.files.count) files)")
        }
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
        // The read has to succeed to re-adopt: a path Folio can list but not read
        // (invalid UTF-8, a permissions blip, a file deleted again between the
        // scan and here) would otherwise blank the note, overwrite its snapshot
        // with "" and hand back a write target over a file that does exist.
        if isSelectionReadOnly, openTabs.contains(sel) {
            readOpenNote(sel, fallback: content)
        } else {
            maybeReloadOpenNote()
        }
    }

    /// If the open note changed on disk (cloud sync / another app / the iOS app)
    /// and we have no pending local save, pull the new content in. Skipping when
    /// a save is pending preserves unsaved local edits.
    private func maybeReloadOpenNote() {
        guard let url = loadedURL else { return }
        do {
            let bytes = try Data(contentsOf: url)
            guard bytes != diskBytes, saveTask == nil else { return }
            // A failed save is still dirty after its debounce has ended. A
            // rename can also change the buffer directly to match its rewrite.
            guard !hasUnsavedEdits || Self.noteText(in: bytes)?.utf8.elementsEqual(content.utf8) == true
            else { return }
            acceptDisk(bytes, at: url, fallback: content)
            updateOutline()
        } catch {
            if Self.isFileMissing(error) {
                if hasUnsavedEdits { flushSave() } else { markMissing(url) }
            } else if !hasUnsavedEdits {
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
            // A file can reappear after a scan missed it.
            fileIDs.insert(url)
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
        diskContent = text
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

    /// The open note's file is gone: snapshot what we're showing and give up the
    /// write target, so nothing can write the file back into existence.
    private func markMissing(_ url: URL) {
        saveTask?.cancel(); saveTask = nil
        cacheContent(content, for: url)
        loadedURL = nil
        if noteReadIssue != nil { noteReadIssue = nil }
        // Drop it from the index here too, not just at the next refresh: the tab
        // has to strike through and Write has to switch off in the same beat the
        // write target goes away, or the UI invites edits that can never land.
        fileIDs.remove(url)
    }

    /// Whether an open note's file is no longer in the vault — trashed, or moved
    /// or renamed by something other than Folio (Finder, git, a sync client). Its
    /// tab deliberately stays open, struck through and read-only: the file may
    /// well come back, and closing tabs out from under someone is worse than
    /// showing one that's crossed out.
    ///
    /// A deletion by *another Folio window* is the one case the watcher doesn't
    /// report: `VaultWatcher` sets `kFSEventStreamCreateFlagIgnoreSelf`, which
    /// suppresses events from this **process**, and windows share one. Such a tab
    /// only strikes through once something else refreshes the vault — clicking it
    /// still lands in the missing state, because `select` trusts the read.
    func isMissing(_ url: URL) -> Bool { !fileIDs.contains(url) }

    /// `isMissing` for the active note.
    var isSelectionMissing: Bool { selection.map(isMissing) ?? false }

    var isSelectionReadOnly: Bool { selection != nil && (loadedURL == nil || noteReadIssue != nil) }

    private func buildTree(_ dir: URL, root: URL, flat: inout [MarkdownFile]) -> [VaultNode] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }

        var nodes: [VaultNode] = []
        for url in entries {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                if ignoredDirs.contains(url.lastPathComponent) { continue }   // skip node_modules etc.
                let children = buildTree(url, root: root, flat: &flat)
                if !children.isEmpty {
                    nodes.append(VaultNode(id: url, name: url.lastPathComponent,
                                           isDirectory: true, children: children))
                }
            } else if Self.mdExtensions.contains(url.pathExtension.lowercased()) {
                let file = MarkdownFile(url: url, vaultRoot: root)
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
        noteByName = [:]
        backlinkMap = [:]
        for f in files { noteByName[f.name.lowercased(), default: []].append(f.url) }

        var tags: [String: [URL]] = [:]
        for f in files {
            let mtime = (try? f.url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let info: (refs: [LinkRef], tags: [String])
            if let cached = linkCache[f.url], cached.mtime == mtime {
                info = (cached.refs, cached.tags)
            } else {
                info = extractInfo(f.url)
                linkCache[f.url] = (mtime, info.refs, info.tags)
            }
            for ref in info.refs where resolve(ref.inner) != nil {
                let dest = resolve(ref.inner)!
                backlinkMap[dest, default: []].append(
                    Backlink(source: f.url, sourceName: f.name, context: ref.context))
            }
            for tag in info.tags { tags[tag, default: []].append(f.url) }
        }
        tagsIndex = tags
        linkCache = linkCache.filter { fileIDs.contains($0.key) }   // drop deleted files
    }

    private func extractInfo(_ url: URL) -> (refs: [LinkRef], tags: [String]) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], []) }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var refs: [LinkRef] = []
        Self.wikiRegex.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m else { return }
            refs.append((
                inner: ns.substring(with: m.range(at: 1)),
                context: ns.substring(with: ns.lineRange(for: m.range))
                    .trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        var tags = TagSyntax.tags(in: text)
        tags.formUnion(Frontmatter.tags(in: text))
        return (refs, Array(tags))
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
        let base = normalizeTarget(target)
        guard !base.isEmpty else { return nil }
        if base.contains("/"), let root = vaultURL {
            let path = base.hasSuffix(".md") ? base : base + ".md"
            let candidate = root.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        let key = ((base as NSString).lastPathComponent as NSString)
            .deletingPathExtension.lowercased()
        return noteByName[key]?.first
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
              fileIDs.contains(id) || openTabs.contains(id) else { return }
        guard flushSave() else { return }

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
        savedAt = nil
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

    /// Open a wikilink target — navigate if it resolves, else create the note.
    /// `inNewTab` carries a ⌘-click through from the click site.
    func openWikilink(_ target: String, inNewTab: Bool = false) {
        if let dest = resolve(target) { select(dest, inNewTab: inNewTab); return }
        guard let root = vaultURL else { return }
        let base = normalizeTarget(target)
        guard !base.isEmpty else { return }
        let dir = selection?.deletingLastPathComponent() ?? root
        let fileName = ((base.hasSuffix(".md") ? base : base + ".md") as NSString).lastPathComponent
        let url = dir.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "# \(base)\n".write(to: url, atomically: true, encoding: .utf8)
        }
        refresh()
        openInEditMode = true        // followed an unresolved link → new note to write
        select(url, inNewTab: true)  // creation is explicit → don't evict the current read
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
        guard Self.mdExtensions.contains(url.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: url.path) else { beep(); return }
        // Compare through resolved symlinks: a vault opened via a symlinked path
        // (e.g. ~/Projects/vapi/dev → vapi-ops) must still claim a file addressed
        // by its real path, and vice versa — otherwise we'd fall through to tier 3
        // and open a duplicate vault for the same folder.
        let resolved = url.resolvingSymlinksInPath().path

        // 1. Already inside the current vault → just select it.
        if let root = vaultURL,
           resolved.hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path + "/") {
            if !selectResolved(url) { beep() }
            return
        }
        // 2. Inside a recent vault (deepest matching prefix wins, so a nested vault
        //    beats its parent) → switch to that vault, then select.
        if let host = recentVaults
            .filter({ resolved.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/") })
            .max(by: { $0.standardizedFileURL.path.count < $1.standardizedFileURL.path.count }) {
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
        if files.contains(where: { $0.id == url }) { select(url, inNewTab: inNewTab); return true }
        let resolved = url.resolvingSymlinksInPath().path
        if let match = files.first(where: { $0.id.resolvingSymlinksInPath().path == resolved }) {
            select(match.id, inNewTab: inNewTab); return true
        }
        return false
    }

    /// Open a *relative* Markdown link destination (`[text](docs/plan.md)`) — the
    /// non-wikilink link form agents and exporters write. The system can't open a
    /// schemeless URL (Finder's "-50" error); resolve it ourselves: against the
    /// current note's folder, then the vault root. Markdown notes navigate in the
    /// current tab like wikilinks; anything else that exists (image, PDF, folder)
    /// opens in its default app; misses beep.
    func openLocalLink(_ raw: String) {
        let decoded = raw.removingPercentEncoding ?? raw
        guard !decoded.isEmpty else { beep(); return }
        var candidates: [URL] = []
        if decoded.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: decoded))
        } else {
            if let noteDir = selection?.deletingLastPathComponent() {
                candidates.append(noteDir.appendingPathComponent(decoded))
            }
            if let root = vaultURL { candidates.append(root.appendingPathComponent(decoded)) }
        }
        for candidate in candidates.map(\.standardizedFileURL) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                // A folder link must never bounce the reader out to Finder: inside
                // the vault it reveals the folder in the explorer; outside (or a
                // folder with no notes, absent from the tree) it's ignored.
                if isInsideVault(candidate), treeContains(candidate) {
                    sidebarRevealRequest = candidate
                }
                return
            }
            if Self.mdExtensions.contains(candidate.pathExtension.lowercased()) {
                // Inside the vault → in-place navigation; outside → the external
                // path (new tab, possibly a vault switch) so it's still reachable.
                if selectResolved(candidate, inNewTab: false) { return }
                openExternalFile(candidate); return
            }
            #if os(macOS)
            NSWorkspace.shared.open(candidate)   // non-note file (image, PDF) → default app
            #endif
            return
        }
        beep()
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

    /// Called by the editor on every edit.
    func contentEdited() {
        updateOutline()
        scheduleSave()
    }

    /// Toggle a task checkbox character (' ' <-> 'x') at a content offset — used
    /// by Reading mode's tappable checkboxes.
    func toggleTask(atContentIndex idx: Int) {
        guard loadedURL != nil else { return }   // note is gone from disk: read-only
        let ns = content as NSString
        guard idx >= 0, idx < ns.length else { return }
        let current = ns.substring(with: NSRange(location: idx, length: 1)).lowercased()
        let new = current == "x" ? " " : "x"
        content = ns.replacingCharacters(in: NSRange(location: idx, length: 1), with: new)
        contentEdited()
    }

    private func updateOutline() {
        let ns = content as NSString
        var items: [OutlineItem] = []
        Self.headingRegex.enumerateMatches(in: content, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            items.append(OutlineItem(
                level: m.range(at: 1).length,
                title: ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces),
                charIndex: m.range.location))
        }
        outline = items
    }

    private func updateBacklinks() {
        backlinks = selection.flatMap { backlinkMap[$0] } ?? []
    }

    func scheduleSave() {
        guard loadedURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
            self?.flushSave()
        }
    }

    /// Record the text we just read for `url` (most-recently-read last).
    private func cacheContent(_ text: String, for url: URL) {
        lastKnownContent[url] = text
        contentCacheOrder.removeAll { $0 == url }
        contentCacheOrder.append(url)
    }

    /// Keep the open tabs' snapshots plus the last few notes read; drop the rest.
    /// Called wherever the tab set changes (every such path persists the session).
    private func pruneContentCache() {
        guard lastKnownContent.count > openTabs.count + contentCacheSlack else { return }
        let keep = Set(openTabs).union(contentCacheOrder.suffix(contentCacheSlack))
        lastKnownContent = lastKnownContent.filter { keep.contains($0.key) }
        contentCacheOrder = contentCacheOrder.filter { keep.contains($0) }
    }

    @discardableResult
    func flushSave() -> Bool {
        saveTask?.cancel(); saveTask = nil
        guard let url = loadedURL, hasUnsavedEdits else { return true }
        do {
            let (bytes, target) = try writeNote(content, to: url, replacing: diskBytes)
            diskBytes = bytes
            diskContent = content
            cacheContent(content, for: url)
            savedAt = Date()
            // The watcher skips our writes, and an old mtime can be cached on
            // the URL itself (especially for a symlink whose inode didn't change).
            var changedNotes: Set<URL> = [url]
            if target != url,
               let path = try? target.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
                changedNotes.insert(URL(fileURLWithPath: path))
            }
            for changed in changedNotes.intersection(fileIDs) {
                linkCache[changed] = nil
                reindexNote(changed)
            }
            updateBacklinks()
            revision &+= 1
        } catch SaveConflict.diskChanged(let removed) {
            return preserveConflictingEdit(at: url, removed: removed)
        } catch {
            reportFileOperation("Folio couldn’t save “\(url.lastPathComponent)”. Your edits are still open.", at: url, error: error)
            return false
        }
        return true
    }

    private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    private static func noteText(in bytes: Data) -> String? {
        let payload = bytes.starts(with: utf8BOM) ? bytes.dropFirst(utf8BOM.count) : bytes[...]
        return String(validating: payload, as: UTF8.self)
    }

    private static func noteBytes(_ text: String, preservingBOMFrom original: Data) -> Data {
        var bytes = original.starts(with: utf8BOM) ? utf8BOM : Data()
        bytes.append(contentsOf: text.utf8)
        return bytes
    }

    private enum SaveConflict: Error {
        case diskChanged(removed: Bool)
    }

    @discardableResult
    private func writeNote(_ text: String, to url: URL, replacing expected: Data? = nil) throws
        -> (bytes: Data, target: URL) {
        // An atomic replacement belongs at the link's target. Replacing the
        // symlink itself would split the two names into independent notes.
        let target = url.resolvingSymlinksInPath()
        let existing: Data
        do {
            existing = try Data(contentsOf: target)
        } catch where expected != nil && Self.isFileMissing(error) {
            throw SaveConflict.diskChanged(removed: true)
        }
        let bytes = Self.noteBytes(text, preservingBOMFrom: expected ?? existing)
        if existing == bytes { return (bytes, target) }
        if let expected, existing != expected {
            throw SaveConflict.diskChanged(removed: false)
        }
        try bytes.write(to: target, options: .atomic)
        return (bytes, target)
    }

    private func preserveConflictingEdit(at url: URL, removed: Bool) -> Bool {
        do {
            let copy = try writeEditCopy(of: url, in: url.deletingLastPathComponent(), label: "conflict")
            // Only release the editor buffer once its contents are safely on
            // disk. If the original was removed, keep it removed.
            loadedURL = nil
            content = diskContent
            savedAt = nil
            linkCache[url] = nil
            refresh()
            let change = removed ? "was removed" : "changed on disk"
            fileOperationMessage = "“\(url.lastPathComponent)” \(change). Your edits were saved as “\(copy.lastPathComponent)”."
            Self.log.notice("save conflict: kept edits in \(copy.path, privacy: .public)")
            beep()
            return true
        } catch {
            reportFileOperation("Folio couldn’t save a conflict copy of “\(url.lastPathComponent)”. Your edits are still open.", at: url, error: error)
            return false
        }
    }

    private func writeEditCopy(of url: URL, in directory: URL, label: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let stamp = formatter.string(from: Date())
        let suffix = UUID().uuidString.prefix(8)
        let base = url.deletingPathExtension().lastPathComponent
        let copy = directory.appendingPathComponent("\(base) (\(label) \(stamp) \(suffix))")
            .appendingPathExtension(url.pathExtension)
        try Self.noteBytes(content, preservingBOMFrom: diskBytes).write(to: copy, options: .atomic)
        return copy
    }

    #if os(macOS)
    func recoverUnsavedEdits() throws -> URL {
        guard let url = loadedURL else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("Folio/Recovered Notes", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        return try writeEditCopy(of: url, in: directory, label: "recovered")
    }
    #endif

    private func reportFileOperation(_ message: String, at url: URL, error: Error) {
        Self.log.error("file operation at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        fileOperationMessage = message
        beep()
    }

    // MARK: - CRUD

    /// Create an untitled note — in `dir` when given (the explorer's "New Note in
    /// Folder"), else in the standard new-note folder.
    func newNote(in dir: URL? = nil) {
        guard let dir = dir ?? newNoteDirectory() else { return }
        let fm = FileManager.default
        var name = "Untitled.md"
        var n = 1
        while fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
            n += 1; name = "Untitled \(n).md"
        }
        createAndOpen(at: dir.appendingPathComponent(name))
    }

    /// Create `<title>.md` (deduping the name if it exists) in the standard
    /// new-note folder and open it for writing. Used by the quick switcher's
    /// create-on-miss so the placement rule stays identical to `newNote()`.
    /// Returns the created (or opened, if it already existed) note's URL.
    @discardableResult
    func createNote(named title: String) -> URL? {
        guard let dir = newNoteDirectory() else { return nil }
        let stripped = title.hasSuffix(".md") ? String(title.dropLast(3)) : title
        // A switcher query is a note *name*, never a path: keep only the last path
        // component so "../escape" or "sub/dir" can't write outside the vault or
        // into a folder that doesn't exist.
        let base = (stripped as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty, base != ".", base != ".." else { return nil }
        let fm = FileManager.default
        var fileName = base + ".md"
        var candidate = dir.appendingPathComponent(fileName)
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            n += 1; fileName = "\(base) \(n).md"
            candidate = dir.appendingPathComponent(fileName)
        }
        return createAndOpen(at: candidate) ? candidate : nil
    }

    /// New notes land in the current note's folder, else the vault root — the one
    /// placement rule shared by every create path.
    private func newNoteDirectory() -> URL? {
        guard let root = vaultURL else { return nil }
        return selection?.deletingLastPathComponent() ?? root
    }

    @discardableResult
    private func createAndOpen(at url: URL) -> Bool {
        do { try "".write(to: url, atomically: true, encoding: .utf8) } catch {
            #if os(macOS)
            NSSound.beep()               // e.g. read-only folder — don't pretend it worked
            #endif
            return false
        }
        refresh()
        openInEditMode = true        // new note → start writing
        select(url, inNewTab: true)  // creation is explicit → don't evict the current read
        return true
    }

    func rename(_ id: URL, to newName: String) {
        // Rename takes a file *name*, not a path — a "/" would silently move the
        // note (or escape the vault); keep only the last component.
        let trimmed = ((newName.trimmingCharacters(in: .whitespacesAndNewlines))
            as NSString).lastPathComponent
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return }
        var fileName = trimmed
        if !Self.mdExtensions.contains((fileName as NSString).pathExtension.lowercased()) { fileName += ".md" }
        let dest = id.deletingLastPathComponent().appendingPathComponent(fileName)
        guard dest != id else { return }
        // Settle any pending save *before* the move: a debounced write captured the
        // old URL, and after the move that URL is gone — the save would be dropped
        // (losing the edit) and the reload that follows would replace the editor's
        // text with the pre-edit contents the move carried across.
        flushSave()
        do {
            try FileManager.default.moveItem(at: id, to: dest)
            let changed = updateLinks(from: id, to: dest)
            if selection == id { selection = dest; loadedURL = dest }
            if let i = openTabs.firstIndex(of: id) { openTabs[i] = dest }   // keep tab on rename
            remapNavigationState(from: id, to: dest)
            if let open = loadedURL, changed.contains(open) {
                content = (try? String(contentsOf: open, encoding: .utf8)) ?? content
            }
            refresh()
            updateOutline()
            persistSession()
        } catch {
            #if os(macOS)
            NSSound.beep()
            #endif
        }
    }

    /// A rename moves the note's URL out from under every URL-keyed navigation
    /// structure; rewrite them all so recency ranking, Back/Forward, and Reopen
    /// Closed Tab keep working across the rename instead of silently skipping it.
    private func remapNavigationState(from old: URL, to new: URL) {
        if let text = lastKnownContent.removeValue(forKey: old) {
            lastKnownContent[new] = text
            contentCacheOrder = contentCacheOrder.map { $0 == old ? new : $0 }
        }
        recentFiles = recentFiles.map { $0 == old ? new : $0 }
        backStack = backStack.map { $0 == old ? new : $0 }
        forwardStack = forwardStack.map { $0 == old ? new : $0 }
        recentlyClosed = recentlyClosed.map { $0 == old ? new : $0 }
        persistRecents()
    }

    /// Rewrite every link that pointed at `old` so it points at `new`, across the
    /// whole vault. Covers both link forms Folio can follow:
    ///   - wikilinks — `[[Note]]`, `[[Note|alias]]`, `[[Note#heading]]`, and the
    ///     path-qualified `[[folder/Note]]`, with or without an extension;
    ///   - Markdown links — `[text](folder/Note.md)`, including `<…>`-wrapped and
    ///     percent-encoded destinations, resolved the way `openLocalLink` does.
    /// Returns the set of files actually changed. A write that fails beeps and is
    /// logged rather than swallowed — a half-applied rewrite is never silent.
    @discardableResult
    private func updateLinks(from old: URL, to new: URL) -> Set<URL> {
        let oldBase = (old.lastPathComponent as NSString).deletingPathExtension
        let newBase = (new.lastPathComponent as NSString).deletingPathExtension
        guard oldBase.caseInsensitiveCompare(newBase) != .orderedSame else { return [] }

        var changed: Set<URL> = []
        var failed: [URL] = []
        // The index still holds the pre-rename URL; read that note at its new home
        // so a note linking to *itself* gets rewritten too.
        for url in files.map({ $0.url == old ? new : $0.url }) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            var updated = rewriteWikilinks(in: text, old: old, oldBase: oldBase, newBase: newBase)
            updated = rewriteMarkdownLinks(in: updated, from: url, old: old, newBase: newBase)
            guard updated != text else { continue }
            do {
                try writeNote(updated, to: url)
                changed.insert(url)
            } catch {
                failed.append(url)
            }
        }
        if !failed.isEmpty {
            let names = failed.map(\.lastPathComponent).joined(separator: ", ")
            Self.log.error("rename: \(failed.count, privacy: .public) note(s) kept stale links after renaming \(oldBase, privacy: .public): \(names, privacy: .public)")
            beep()
        }
        return changed
    }

    /// `[[` + target, stopping at the alias/heading separator or the closing `]]`.
    private static let wikiTargetRegex = try! NSRegularExpression(
        pattern: "\\[\\[([^\\[\\]\\n]*?)(?=[|#]|\\]\\])")

    /// The destination of a Markdown link — either `<…>`-wrapped or a bare token,
    /// which stops before any ` "title"` so titles are left untouched.
    private static let mdDestRegex = try! NSRegularExpression(
        pattern: "\\]\\((<[^>\\n]*>|[^()\\s\\n]*)")

    /// Destinations are rewritten in place, back to front, so that the ranges taken
    /// from the original text stay valid as the string shrinks or grows.
    private func rewrite(_ text: String, _ rx: NSRegularExpression,
                         _ replacement: (String) -> String?) -> String {
        let ns = text as NSString
        var out = text
        for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let range = m.range(at: 1)
            guard range.location != NSNotFound,
                  let new = replacement(ns.substring(with: range)) else { continue }
            out = (out as NSString).replacingCharacters(in: range, with: new)
        }
        return out
    }

    private func rewriteWikilinks(in text: String, old: URL,
                                  oldBase: String, newBase: String) -> String {
        rewrite(text, Self.wikiTargetRegex) { target in
            let trimmed = target.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let ext = (trimmed as NSString).pathExtension
            let hasMdExtension = Self.mdExtensions.contains(ext.lowercased())
            let bare = hasMdExtension ? (trimmed as NSString).deletingPathExtension : trimmed
            guard (bare as NSString).lastPathComponent
                .caseInsensitiveCompare(oldBase) == .orderedSame else { return nil }
            // A path-qualified link is only ours if the path really names this note;
            // a same-named note in another folder must be left alone.
            if bare.contains("/"), !wikiPath(bare, names: old) { return nil }

            let dir = (bare as NSString).deletingLastPathComponent
            var rebuilt = dir.isEmpty ? newBase : (dir as NSString).appendingPathComponent(newBase)
            if hasMdExtension { rebuilt += "." + ext }
            // Keep whatever padding the author wrote inside the brackets.
            let leading = target.prefix { $0 == " " || $0 == "\t" }
            let trailing = String(target.reversed().prefix { $0 == " " || $0 == "\t" })
            return leading + rebuilt + trailing
        }
    }

    /// Whether a path-qualified wikilink target names `old`. Mirrors `resolve()`:
    /// the path is vault-root-relative, extension optional.
    private func wikiPath(_ target: String, names old: URL) -> Bool {
        guard let root = vaultURL else { return false }
        let rel = target.hasPrefix("/") ? String(target.dropFirst()) : target
        let candidate = root.appendingPathComponent(rel).standardizedFileURL.path
        let stripped = (old.standardizedFileURL.path as NSString).deletingPathExtension
        return candidate.compare(stripped, options: .caseInsensitive) == .orderedSame
    }

    /// Characters a bare Markdown destination can carry unescaped. `(`/`)` would
    /// close the link early, so they come out of the URL-path set.
    private static let mdDestAllowed = CharacterSet.urlPathAllowed
        .subtracting(CharacterSet(charactersIn: "()"))

    private func rewriteMarkdownLinks(in text: String, from file: URL,
                                      old: URL, newBase: String) -> String {
        rewrite(text, Self.mdDestRegex) { raw in
            let angled = raw.hasPrefix("<") && raw.hasSuffix(">")
            let body = angled ? String(raw.dropFirst().dropLast()) : raw
            // A `#heading` fragment rides along verbatim.
            let fragment = body.firstIndex(of: "#").map { String(body[$0...]) } ?? ""
            let path = String(body.dropLast(fragment.count))
            // Leave anything that isn't a vault-relative file path alone.
            guard !path.isEmpty,
                  path.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*:", options: .regularExpression) == nil
            else { return nil }
            let decoded = path.removingPercentEncoding ?? path
            guard resolves(decoded, from: file, to: old) else { return nil }

            let ext = (decoded as NSString).pathExtension
            var component = ext.isEmpty ? newBase : newBase + "." + ext
            // Re-encode if the link already was, or if the new name would otherwise
            // break the destination (a space or paren ends it).
            if !angled, path != decoded
                || component.rangeOfCharacter(from: Self.mdDestAllowed.inverted) != nil {
                component = component
                    .addingPercentEncoding(withAllowedCharacters: Self.mdDestAllowed) ?? component
            }
            let dir = (path as NSString).deletingLastPathComponent
            let rebuilt = (dir.isEmpty ? component
                                       : (dir as NSString).appendingPathComponent(component)) + fragment
            return angled ? "<" + rebuilt + ">" : rebuilt
        }
    }

    /// Whether a Markdown link destination written in `file` points at `old` —
    /// resolved against the note's own folder first, then the vault root, as
    /// `openLocalLink` does.
    private func resolves(_ path: String, from file: URL, to old: URL) -> Bool {
        var candidates: [URL] = []
        if path.hasPrefix("/") { candidates.append(URL(fileURLWithPath: path)) }
        else { candidates.append(file.deletingLastPathComponent().appendingPathComponent(path)) }
        if let root = vaultURL { candidates.append(root.appendingPathComponent(path)) }
        let target = old.standardizedFileURL.path
        return candidates.contains {
            $0.standardizedFileURL.path.compare(target, options: .caseInsensitive) == .orderedSame
        }
    }

    func delete(_ id: URL) {
        if loadedURL == id, !flushSave() { return }
        do {
            try FileManager.default.trashItem(at: id, resultingItemURL: nil)
        } catch {
            reportFileOperation("Folio couldn’t move “\(id.lastPathComponent)” to the Trash.", at: id, error: error)
            return
        }
        let wasActive = selection == id
        if wasActive { loadedURL = nil; noteReadIssue = nil }
        let idx = openTabs.firstIndex(of: id)
        openTabs.removeAll { $0 == id }
        refresh()
        if wasActive {
            selection = nil
            if let idx, !openTabs.isEmpty {
                select(openTabs[min(idx, openTabs.count - 1)])
            } else {
                content = ""; outline = []; backlinks = []; loadedURL = nil
            }
        }
        persistSession()
    }
}

private extension Duration {
    /// Whole milliseconds, for perf log lines.
    var ms: Int { Int(components.seconds * 1000) + Int(components.attoseconds / 1_000_000_000_000_000) }
}
