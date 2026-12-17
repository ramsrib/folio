# Folio

A calm, read-only, git-aware document reader for macOS, built for reading and reviewing Markdown and HTML files in agent-managed repositories.

Folio is a native SwiftUI and AppKit app backed by a local `WKWebView` canvas. It opens your existing files in place with zero vault setup, zero editor clutter, and zero writes to disk.

## Why Folio?

When coding agents (Claude Code, Codex, and friends) author proposals, runbooks, architecture docs, and HTML decks inside a repository, reading happens outside the terminal while edits happen back in the agent session. Code editors and terminals are built for writing, not long-form reading and review.

Folio focuses completely on the reading side of that loop: fast scanning, rendered inline diffs, git worktree switching, and one-keystroke citations you can paste straight back to your agent.

## Install

Requires **macOS 27+** on Apple Silicon. Releases are Developer ID-signed and notarized by Apple.

```bash
brew install --cask ramsrib/tap/folio
```

Or download the latest `.dmg` or `.zip` directly from [GitHub Releases](https://github.com/ramsrib/folio/releases).

## What Folio Does

### Readable Markdown and Local HTML
- **Standards-first Markdown:** Full CommonMark and GFM rendering via `apple/swift-markdown` (`cmark-gfm`) with real YAML frontmatter parsing (`jpsim/Yams`).
- **Clean document masthead:** Surfaces `status`, `visibility`, and `last_updated` at a glance, with collapsible **Related**, **Backlinks**, and **Properties** drawers tucked neatly to the right.
- **Wide blocks that breathe:** Wide GFM tables (with sticky first columns), syntax-highlighted code blocks, offline **Mermaid** diagrams (theme-matched, zero network dependency), and crisp ASCII diagrams break cleanly past the reading column.
- **Rich Markdown extras:** Callouts (`> [!note]`, `> [!warning]`), footnotes, `<details>/<summary>`, read-only task lists, local images, and opt-in remote images.
- **Sandboxed `.html` artifacts:** Open local HTML decks, reports, and previews (`folio deck.html`) right in a tab alongside Markdown docs.
- **Themes and typography:** Five themes (**System**, **Light**, **Dark**, **Paper**, and **Frosted**), three reading fonts (**System**, **Serif**, **Monospace**), adjustable text size and measure, and optional full-width layout (`⌘,`).

### Git, Worktrees, and Inline Diffs
- **100% read-only and lock-free:** Respects `.gitignore` via `git ls-files` with `GIT_OPTIONAL_LOCKS=0`, so Folio never touches `.git/index.lock` or contends with active agents. You can still open any gitignored or hidden file on demand from the terminal.
- **Tree and Recent sidebar views:** Switch between the folder tree (with `M`/`A`/`?` git status badges and dirty-folder indicators) and a **Recent** view that pins uncommitted docs at the top.
- **Worktree switcher:** Automatically detects sibling `git worktree` checkouts so you can jump between `main` and active agent branches from the sidebar or Command Palette (`⌘P`).
- **Inline Rendered Diff (`⌘D`):** Highlights word-level additions and removals directly inside the rendered document against **Uncommitted**, **Previous Commit** (the file's own previous commit), or **Since Opened** (everything changed since you opened the tab).

### Read-to-Agent Feedback Loop
- **Copy Quote with Source Ref (`⇧⌘C`):** Copies your selection with the exact repo-relative path, heading, and AST-derived line numbers (for example `` `docs/proposals/gateway.md` (§ Target architecture, L42-48) ``), ready to paste into your agent session.
- **Clickable repo code references:** Inline code spans pointing to real files or `file:line` (`scripts/deploy/rollout.sh:42`) open an in-window preview with **Copy Ref** and **Open in Editor**, or `⌘`-click to jump straight to your editor.
- **Open in External Editor (`⌘E`):** Hand off any file to System Default, Cursor, Visual Studio Code, or Zed when you want to edit by hand.

### Fast Navigation and Search
- **Quick Switcher (`⌘O` / `⌘K`):** Recency-weighted fuzzy file search, `#` prefix for headings in the current document, and `⌘↩` to open in a new tab.
- **Repository Search (`⇧⌘F`):** Fast mtime-cached full-text search with multi-word AND matching, quoted exact phrases, and **All** / **Changed** / **docs/** scope pills.
- **Find in Page (`⌘F`):** Searches prose, tables, code blocks, and collapsed frontmatter properties alike (auto-expanding properties when jumping to a match).
- **One repository per window:** Session-restored tabs, back/forward history (`⌘[`/`⌘]` and two-finger swipe), hover outline, `#tags` browser (`⇧⌘Y`), backlinks from standard Markdown links and `related:` frontmatter, and live auto-reload via FSEvents.

## Keyboard Shortcuts

Press `⌘/` anytime inside Folio to open the searchable shortcut sheet.

| Action | Shortcut |
| --- | --- |
| Quick switcher | `⌘O` or `⌘K` |
| Search in repository | `⇧⌘F` |
| Command palette | `⌘P` |
| Toggle sidebar | `⌘B` |
| Toggle inline diff | `⌘D` |
| Copy quote with reference | `⇧⌘C` |
| Open in external editor | `⌘E` |
| Find in page | `⌘F` |
| Browse tags | `⇧⌘Y` |
| Switch repository / worktree | `⇧⌘O` |
| Settings / Shortcuts | `⌘,` / `⌘/` |
| Vim scrolling | `j`/`k`, `h`/`l`, `d`/`u`, `gg`/`G`, `Space`/`⇧Space` |

## Opening from the Terminal

Open any repository, Markdown file, or HTML artifact directly with `open` or `folio://` deep links:

```bash
open -a Folio note.md
open -a Folio deck.html

open "folio://open?vault=$(pwd)"
open "folio://open?vault=$(pwd)&file=docs/plan.md"
open "folio://open?file=$(pwd)/README.md"
```

Add a small `folio` helper to your `~/.zshrc` (or `~/.bashrc`):

```bash
folio() {
  local a="${1:-.}" p key=file
  if [[ -d $a ]]; then p=$(cd -- "$a" && pwd); key=vault
  elif [[ -f $a ]]; then p="$(cd -- "$(dirname -- "$a")" && pwd)/$(basename -- "$a")"
  else echo "folio: no such file or directory: $a" >&2; return 1; fi
  open "folio://open?$key=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$p")"
}
```

Then run `folio` in any repo root, or `folio docs/proposal.md` to open a specific file.

## Build from Source

Requires **macOS 27+** and a **Swift 6.4+** toolchain.

```bash
make build      # compile the SwiftPM target
make run        # dev loop straight from SwiftPM
make test       # run unit tests and headless WKWebView layout invariants
make visual     # render visual PNG snapshots to build/visual/
make app        # package build/Folio.app
make open       # package and launch build/Folio.app
make install    # package and install to /Applications/Folio.app
make clean      # remove build artifacts
```

Releases are built, signed, notarized, and published to GitHub Releases and the Homebrew tap via GitHub Actions (`make release`). See [RELEASE.md](RELEASE.md) for details.

## Docs and Project Layout

- [VISION.md](VISION.md): product thesis, design principles, and future direction
- [ARCHITECTURE.md](ARCHITECTURE.md): rendering pipeline, git/worktree layer, security model, and AppKit/SwiftUI notes
- [RELEASE.md](RELEASE.md): signing, notarization, and Homebrew release workflow

```text
Sources/Folio/
  Models/         file identity, vault tree, code ranges, fuzzy match, link index
  Storage/        DocumentSource, GitRepoService, VaultStore, FSEvents watcher, YAML frontmatter, settings
  Reading/        MarkdownHTMLRenderer (swift-markdown), DocumentDiff, WebNoteView, scheme handlers
  Search/         mtime-cached repository content search
  Views/          macOS SwiftUI/AppKit chrome (sidebar, tabs, palettes, diff bar, code preview, settings)
  Resources/Web/  bundled offline folio.css, folio.js, mermaid.min.js
```

## License

MIT. See [LICENSE](LICENSE).
