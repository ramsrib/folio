<p align="center">
  <img src="Resources/AppIcon/FolioAppIcon-mac.png" width="128" height="128" alt="Folio app icon">
</p>

<h1 align="center">Folio</h1>

<p align="center">
  <strong>Read-only, git-aware document reader for macOS.</strong><br>
  Open any repository, review Markdown and HTML in place, and cite exact lines back to your agent.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#features">Features</a> ·
  <a href="#read-only-by-design">Read-only by design</a> ·
  <a href="#keyboard-shortcuts">Shortcuts</a> ·
  <a href="https://github.com/ramsrib/folio/releases/latest">Latest Release</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/reader-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/reader-light.png">
    <img src="docs/images/reader-light.png" width="840" alt="Folio reading an architecture proposal with git status sidebar, document masthead, Mermaid diagram, and comparison table">
  </picture>
</p>

Folio is an open-source macOS reader for Markdown and local HTML documents inside git repositories. It opens your files right where they live with a native SwiftUI and AppKit shell over a local `WKWebView` canvas, with zero vault setup and zero editor clutter.

When coding agents (Claude Code, Codex, and friends) write specs, proposals, runbooks, and HTML decks in a repo, reading and reviewing happens outside the terminal while edits happen back in your agent session. Folio is built for the reading side of that loop.

## Install

Requires an Apple Silicon Mac running **macOS 27** or later. Releases are Developer ID-signed and notarized by Apple.

```bash
brew install --cask ramsrib/tap/folio
open /Applications/Folio.app
```

To update:

```bash
brew upgrade --cask folio
```

You can also download the latest `.dmg` or `.zip` directly from [GitHub Releases](https://github.com/ramsrib/folio/releases).

## Getting started

1. **Open a repository or file.** Run `open -a Folio .` from a repo root, open a specific `.md` or `.html` file, or pick a folder from inside Folio (`⌥⌘O`).
2. **Add a terminal helper (optional).** Drop this `folio` function into `~/.zshrc` (or `~/.bashrc`) so you can run `folio` or `folio docs/proposal.md` anywhere:

```bash
folio() {
  local a="${1:-.}" p key=file
  if [[ -d $a ]]; then p=$(cd -- "$a" && pwd); key=vault
  elif [[ -f $a ]]; then p="$(cd -- "$(dirname -- "$a")" && pwd)/$(basename -- "$a")"
  else echo "folio: no such file or directory: $a" >&2; return 1; fi
  open "folio://open?$key=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$p")"
}
```

3. **Navigate from the keyboard.** Press `⌘O` to jump between files, `⌘D` to view inline git diffs, and `⇧⌘C` to copy a quote with exact file path, heading, and line numbers straight back to your agent.

## Features

### Calm, standards-first reading

Folio renders CommonMark and GFM faithfully using `apple/swift-markdown` (`cmark-gfm`) and parses real YAML frontmatter with `Yams`.

- **Structured single-row masthead:** keeps `status`, `visibility`, `last_updated`, and external links readable at a glance on the left, with collapsible **Related**, **Backlinks**, and **Properties** drawers tucked neatly on the right.
- **Unified column with per-page Wide Layout (`⇧⌘L`):** keeps headings, prose, tables, code blocks, Mermaid diagrams, and images aligned on one clean rail by default, with a one-click per-page wide layout toggle (`⇧⌘L`) for dense matrices and benchmark docs.
- **Rich Markdown, image lightbox, and local HTML:** supports wrapped sticky-header GFM tables, syntax-highlighted code blocks with hover Copy, theme-matched offline **Mermaid** diagrams, crisp ASCII diagrams, automatic `<figcaption>` image captions with click-to-zoom lightbox, callouts (`> [!note]`, `> [!warning]`), footnotes, `<details>/<summary>`, read-only task lists, and sandboxed local `.html` decks or reports right in a tab.
- **Themes and typography:** choose from **System**, **Light**, **Dark**, **Paper**, and **Frosted** themes, three reading fonts (**System**, **Serif**, **Monospace**), adjustable measure and text size, or global full-width mode (`⌘,`).

### Git, worktrees, and inline diffs

Folio understands repositories without getting in the way of active agents.

- **Files and date-grouped Recent sidebar views:** browse folders with `M`/`A`/`?` git status badges and dirty-folder dots, or switch to **Recent** (grouped by Uncommitted, Today, Yesterday, Last 7 Days, Last 30 Days, and Month).
- **Worktree switcher:** automatically detects sibling `git worktree` checkouts so you can hop between `main` and active agent branches from the sidebar footer or Command Palette (`⌘P`).
- **Inline Rendered Diff (`⌘D`):** highlights word-level additions and removals directly inside the rendered document against **Uncommitted**, **Previous Commit** (the file's own previous commit), or **Since Opened** (everything changed since you opened the tab).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/diff-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/diff-light.png">
    <img src="docs/images/diff-light.png" width="840" alt="Folio showing word-level inline git diffs directly inside the rendered Markdown document">
  </picture>
</p>

### Fast feedback loop back to your agent

- **Copy Quote with Source Ref (`⇧⌘C`):** copies the selected text alongside its exact repo-relative path, heading, and AST-derived line numbers (for example `` `docs/proposals/gateway.md` (§ Summary, L24-28) ``), ready to paste into your agent session.
- **Clickable repo code references:** inline code spans pointing to real files or `file:line` (`scripts/deploy/rollout.sh:42`) open an in-window preview with **Copy Ref** and **Open in Editor**, or `⌘`-click to jump straight into your editor.
- **Open in External Editor (`⌘E`):** hand off any document to System Default, Cursor, Visual Studio Code, or Zed when you want to edit by hand.

### Built for keyboard-first navigation

- **Quick Switcher (`⌘O` / `⌘K`):** recency-weighted fuzzy file switcher, `#` prefix for headings in the current document, and `⌘↩` to open in a new tab.
- **Repository Search (`⇧⌘F`):** fast mtime-cached full-text search with multi-word AND matching, quoted exact phrases, and **All** / **Changed** / **docs/** scopes.
- **Find in Page (`⌘F`):** searches prose, tables, code blocks, and collapsed frontmatter properties (auto-expanding properties when jumping to a match).
- **One repository per window:** session-restored tabs, back/forward history (`⌘[`/`⌘]` and two-finger swipe), hover outline, `#tags` browser (`⇧⌘Y`), backlinks from standard Markdown links and `related:` frontmatter, Vim-style scrolling, and live auto-reload via FSEvents.

## Read-only by design

**Folio never writes to your repository.** There are no file mutation paths, no hidden metadata folders, and no proprietary vault format. Your repo stays clean plain files on disk.

**Lock-free git integration.** All git queries run with `GIT_OPTIONAL_LOCKS=0`, so Folio never takes `.git/index.lock` or collides with coding agents committing in the background. `.gitignore` is respected by default, while opening any gitignored or hidden file from the terminal still works on demand.

**Offline by default.** Mermaid rendering and syntax highlighting are bundled inside the app with zero network dependency. Remote images are blocked until you explicitly opt in under **Settings** (`⌘,`).

## Keyboard shortcuts

Press `⌘/` anytime in Folio to open the searchable shortcut reference.

| Action | Shortcut |
| --- | --- |
| Quick switcher | `⌘O` or `⌘K` |
| Search in repository | `⇧⌘F` |
| Command palette | `⌘P` |
| Toggle sidebar | `⌘B` |
| Toggle inline diff | `⌘D` |
| Toggle wide layout (per page) | `⇧⌘L` |
| Copy quote with reference | `⇧⌘C` |
| Open in external editor | `⌘E` |
| Find in page | `⌘F` |
| Browse tags | `⇧⌘Y` |
| Switch repository / worktree | `⇧⌘O` |
| Settings / Shortcuts | `⌘,` / `⌘/` |
| Vim scrolling | `j`/`k`, `h`/`l`, `d`/`u`, `gg`/`G`, `Space`/`⇧Space` |

## Build from source

Requires **macOS 27+** and a **Swift 6.4+** toolchain.

```bash
git clone https://github.com/ramsrib/folio && cd folio
make build      # compile the SwiftPM target
make run        # dev loop straight from SwiftPM
make test       # run unit tests and headless WKWebView layout invariants
make visual     # render visual PNG snapshots to build/visual/
make install    # package and install to /Applications/Folio.app
```

## Documentation

For contributors and anyone curious about the internals:

- [`VISION.md`](VISION.md): product thesis, design principles, and future direction
- [`ARCHITECTURE.md`](ARCHITECTURE.md): rendering pipeline, git/worktree layer, security model, and AppKit/SwiftUI notes
- [`RELEASE.md`](RELEASE.md): Developer ID signing, Apple notarization, and Homebrew release workflow

Issues and pull requests are welcome.

## Security

Report a security problem privately, not in a public issue: see
[SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
