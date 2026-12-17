# Folio

A **read-only, git-aware document reader** for **macOS** built for **agent-managed repositories**.
Native Swift / SwiftUI / AppKit shell over a persistent local `WKWebView` canvas, opening your
existing `.md` and `.html` files in place.

**The use case it's built for:** agents (Claude Code, Codex, and friends) author, structure, and
version the docs in a repository; you review them in Folio, then steer edits back in your agent
session. Folio is 100% read-only—engineered for scanning, searching, diffing, and extracting exact
citations across living project docs without editor chrome or accidental mutations.

## What works today (macOS)

**Reading & Standard Markdown + HTML**
- Spec-compliant CommonMark + GFM rendering powered by **`apple/swift-markdown` (`cmark-gfm`)** and
  real YAML frontmatter parsing via **`jpsim/Yams`**.
- **Active Frontmatter Strip:** surfaces `status` pills, `visibility` badges (e.g. *internal only*),
  `last_updated`, one-click external links (`Linear`, `Notion`, `GitHub`), and clickable **`related:`**
  document chips above an expandable full-YAML Properties drawer.
- **Wide tables & rich blocks:** horizontally scrollable GFM tables with column alignment, syntax-highlighted
  code blocks (including SQL & diff) with **Copy Code** buttons, crisp ASCII box-diagram rendering,
  offline **Mermaid** diagrams (bundled `mermaid.min.js`, zero network dependency), callouts
  (`> [!note]`, `> [!warning]`, …), footnotes, `<details>/<summary>`, read-only task checkboxes,
  local images, and opt-in remote images.
- **Local `.html` artifacts:** open repo-scoped HTML decks, dashboards, and diagram previews
  (`folio deck.html`) right in a sandboxed tab alongside Markdown docs.
- **Full-document `⌘F` find-in-page:** searches across prose, tables, code blocks, and collapsed
  frontmatter properties alike (auto-expanding properties when jumping to a hit inside them).
- **Vim-style scrolling:** `j`/`k`/`h`/`l`, `d`/`u` (`⌃D`/`⌃U`), `gg`/`G`, `space`/`⇧space` (`⌃F`/`⌃B`).

**Git, Worktrees & `.gitignore` Awareness**
- **`.gitignore`-first indexing:** respects `.gitignore` (via read-only `git ls-files` with
  `GIT_OPTIONAL_LOCKS=0`, so Folio never takes `.git/index.lock` or contends with active agents).
  Keeps `docs/` clean from thousands of ephemeral files in `tmp/` or `debug/`, while still letting
  `folio tmp/.../report.md` open any gitignored or hidden file on demand in its own tab.
- **Tree | Recent sidebar modes:** switch between the folder tree (with `M`/`A`/`?` git status
  badges and dirty folder dots) and a **Recent** view that pins uncommitted changed docs above
  recently modified files.
- **Worktree switcher:** detects sibling `git worktree`s (`git worktree list`) so you can jump
  between `main` and active agent worktrees from the sidebar footer or `⌘P` Command Palette.
- **Inline Rendered Diff (`⌘D`):** highlight added blocks and deleted chunks directly inside the
  rendered document against **`HEAD`**, **`HEAD~1`** (last commit), or **Last Viewed** (what an
  agent changed since you last opened the tab).

**Read → Agent-Session Loop**
- **Copy Quote with Source Ref (`⇧⌘C`):** copies the selected text with exact repo-relative path,
  section heading, and AST-derived line numbers (`` `docs/proposals/gateway.md` (§ Target architecture, L42–48): ``)
  ready to paste straight into your agent session.
- **Clickable Repo Code References:** inline code spans matching real repo files or `file:line`
  (`scripts/deploy/rollout.sh:42`) open a quick in-window code preview overlay (with Copy Ref and
  Open in Editor), or `⌘`-click to jump directly into your configured editor.
- **Open in Editor (`⌘E`):** configurable external editor (System Default, Cursor, VS Code, Zed)
  for the rare case you want to hand-edit a file.

**Navigating, Links & Windows**
- **⌘O / ⌘K** — fuzzy quick switcher (recency-weighted, `#` prefix for headings, `⌘↵` new tab).
- **⇧⌘F** — repo-wide content search (AND words + quoted exact phrases, live mtime-cached scan,
  scoped by **All** | **Changed** | **docs/**).
- **Backlinks** built from standard relative Markdown links (`[doc](../foo.md)`), frontmatter
  `related:` lists, and passive `[[wikilinks]]`.
- **One repository per window**, session-restored tabs, back/forward history (`⌘[`/`⌘]` + trackpad
  swipe), hover outline, `#tags` browser (`⇧⌘Y`), live FSEvents reloading, and `folio://open?vault=…&file=…`
  deep links.

## Opening from the terminal

```bash
open -a Folio note.md
open -a Folio deck.html

open "folio://open?vault=$(pwd)"
open "folio://open?vault=$(pwd)&file=docs/plan.md"
open "folio://open?file=$(pwd)/README.md"
```

```bash
folio() {
  local a="${1:-.}" p key=file
  if [[ -d $a ]]; then p=$(cd -- "$a" && pwd); key=vault
  elif [[ -f $a ]]; then p="$(cd -- "$(dirname -- "$a")" && pwd)/$(basename -- "$a")"
  else echo "folio: no such file or directory: $a" >&2; return 1; fi
  open "folio://open?$key=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$p")"
}
```

## Build & run

Requires **macOS 27+** and a **Swift 6.4+** toolchain.

```bash
make build      # swift build
make run        # dev loop — run straight from SwiftPM
make test       # swift test
make app        # package build/Folio.app (bundles Folio_Folio.bundle resources)
make open       # package, then launch build/Folio.app
make install    # package and install to /Applications/Folio.app
make clean
```

Releases are signed, notarized, and published to GitHub Releases and the Homebrew tap via
`make release` — see [`RELEASE.md`](RELEASE.md).

## Architecture & Vision

- [`VISION.md`](VISION.md) — product thesis, principles, and future direction (including the
  mobile data/sync track).
- [`ARCHITECTURE.md`](ARCHITECTURE.md) — rendering pipeline, git/worktree layer, security model,
  and AppKit/SwiftUI notes.

## Layout

```text
Sources/Folio/
  Models/         file identity, vault tree, code ranges, fuzzy match, link index
  Storage/        DocumentSource, GitRepoService, VaultStore, FSEvents watcher, YAML Frontmatter, settings
  Reading/        MarkdownHTMLRenderer (swift-markdown), DocumentDiff, WebNoteView, scheme handlers
  Search/         mtime-cached repo-wide content search
  Views/          macOS SwiftUI/AppKit shell — sidebar (Tree/Recent), tabs, palettes, diff bar, code preview
  Resources/Web/  bundled offline folio.css, folio.js, mermaid.min.js
```

## License

MIT — see [LICENSE](LICENSE).
