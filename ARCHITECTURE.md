# Folio — Architecture Notes (V2)

> Why Folio V2 is built the way it is. [`README.md`](README.md) documents what works;
> [`VISION.md`](VISION.md) explains the product thesis.

## Stores & Boundaries

- **`DocumentSource`** (`Sources/Folio/Storage/DocumentSource.swift`): narrow read-only repository
  contract (bytes read, git snapshot, historical git revision read). Today backed by
  `LocalRepoSource`; designed so a future remote/mobile daemon slots in without touching rendering.
- **`VaultStore`** (`Sources/Folio/Storage/VaultStore.swift`): per-window `@MainActor` store holding
  the repo tree, flat file list, git snapshot, active document text, tabs, history, recents,
  last-viewed diff snapshots, ad-hoc ignored opens, and derived link/tag indexes. **Zero write paths.**
- **`UIState`**: per-window overlay/palette flags, diff bar state (`showDiff`, `diffBaseline`), and
  cross-view pulses (`escapePulse`, `copyReferencePulse`, `sidebarFilterFocus`, `pendingFind`).
- **`AppSettings`**: app-wide appearance, typography, remote-image policy, external editor, and
  `.gitignore` toggle.

## Rendering Pipeline: Native Chrome + Persistent `WKWebView` Canvas

All window chrome (titlebar, tabs, sidebar Tree/Recent views, palettes, find bar, diff bar, outline,
backlinks, code preview overlay, menus, shortcuts, trackpad gestures) is native SwiftUI/AppKit.
Only the document viewport is a persistent local `WKWebView` (`WebNoteView` / `FolioWebView`):

1. **Parsing:** `Frontmatter.parse` (`Yams`) splits leading YAML frontmatter and preserves exact
   `bodyLineOffset` / `bodyCharOffset`. `MarkdownHTMLRenderer` (`apple/swift-markdown` / `cmark-gfm`)
   walks the AST and emits semantic HTML5 with 1-based `data-line-start` / `data-line-end` on every
   block and GitHub-compatible heading slugs + `data-anchor` offsets.
2. **Instant DOM Swaps:** `WebNoteView` loads its base shell (`folio-asset://web/folio.css`,
   `mermaid.min.js`, `folio.js`) once per window. Tab switches and FSEvents reloads swap `#folio-root`
   in place via `window.Folio.setDocument(...)` with scroll-offset memory and preservation.
3. **Security & Isolation:**
   - `FolioAssetSchemeHandler` (`folio-asset://web/...`) serves only bundled assets from `Bundle.module`.
   - `FolioLocalFileSchemeHandler` (`folio-file://local/...`) jails local image loads strictly inside
     the open repository root (or the active file's parent directory for ad-hoc opens).
   - Strict CSP on rendered Markdown; remote `https://` images are opt-in; raw HTML is sanitized
     (stripping `<script>`, `<iframe>`, `on*=`, and `javascript:`).
   - Relative Markdown links are encoded as `folio://local?target=...` in Swift so `WKWebView` never
     mangles `../` traversal against the base URL.
   - Standalone `.html` / `.htm` artifacts render in an isolated `LocalHTMLArtifactView`
     (`nonPersistent()` data store, file access scoped to the repo root, external links bounced to
     the system browser).
4. **Full-Document Find & Citations:** `folio.js` walks every visible text node (including tables,
   code blocks, and collapsed `<details>` frontmatter properties) for `⌘F`, and walks
   `[data-line-start]` / `[data-line-end]` + nearest preceding heading for `⇧⌘C` quote references.

## Git, `.gitignore`, and Worktrees

`GitRepoService` (`Sources/Folio/Storage/GitRepoService.swift`) runs read-only `/usr/bin/git`
subcommands with `GIT_OPTIONAL_LOCKS=0` and `GIT_TERMINAL_PROMPT=0` (and a zero-process `.git`
ancestor check so non-git directories pay zero spawn cost):

- **`.gitignore` pruning:** `git ls-files --others --ignored --exclude-standard --directory -z`
  returns ignored directories collapsed at their boundary (e.g. `tmp/`, `debug/`), letting
  `VaultStore.buildTree` skip entire scratch subtrees before enumerating them.
- **Ad-hoc ignored opens:** `selectResolved` admits any existing `.md`/`.html` file opened via CLI,
  deep link, or local link into `adHocFiles` even when excluded from the sidebar tree.
- **Status & worktrees:** `git status --porcelain=v1 -uall -z` powers `M`/`A`/`?` badges, dirty
  folder dots, the **Recent** sidebar view, and the **Changed** search scope; `git worktree list
  --porcelain` populates the worktree switcher.
- **Inline Rendered Diffs (`DocumentDiff`):** compares current text against `HEAD`, `HEAD~1`, or
  `VaultStore.lastViewedSnapshot` via Swift's `CollectionDifference`, producing a
  `MarkdownHTMLRenderer.DiffOverlay` that marks added blocks/rows and inserts deleted chunks inline.

## Search & Link Indexes

- **`⇧⌘F` (`ContentSearchModel`):** scan-at-query-time with an mtime-keyed cache that lives only
  while the search palette is open, scoped by **All**, **Changed**, or **docs/**.
- **Backlinks & tags:** incrementally patched on FSEvents via `mtime`-keyed `linkCache`. Backlinks
  index standard relative Markdown links, YAML frontmatter `related:` entries, and passive
  `[[wikilinks]]`, skipping fenced/inline code via `CodeRanges` (backed by `swift-markdown` AST).

## Windows & AppKit Notes

`WindowCoordinator` owns one-repo-per-window identity, per-repo frame persistence, session restore,
and external-open routing (`.handlesExternalEvents(matching: [])` + `.restorationBehavior(.disabled)`
so SwiftUI never mints ghost windows). Palettes use `PaletteTextField` (`NSTextView`, avoiding the
shared `NSTextField` field editor), and menu commands use `@FocusedObject` so enabled states stay
live.
