# Folio — Vision (V2)

Folio is a **fast, native, read-only, git-aware document reader for agent-managed repositories**.

The original V1 vision treated Obsidian as the reference point (a personal knowledge-base editor
with wikilinks, Live Preview writing, templates, daily notes, and a graph view). Real-world agent
workflows evolved differently:

- **Agents author, organize, and version documents inside project repositories** (typically git
  repos on disk, outputting standard Markdown and HTML artifacts).
- **Humans review those documents outside the agent harness**—because terminals and chat panes are
  poor reading surfaces—and **give feedback back inside the agent session**.
- **Standard Markdown + YAML + HTML beats proprietary PKM syntax.** In real agent-managed repos,
  relative Markdown links, YAML frontmatter (`status`, `visibility`, `related:`, external links),
  wide comparison tables, code/file references, Mermaid diagrams, and standalone HTML decks/dashboards
  dominate over Obsidian-specific syntax.

---

## Core Principles

1. **100% Read-Only.** Folio never mutates your repository. No Live Preview editor, no autosave
   race conditions, no file CRUD. When you occasionally want to hand-edit a file, `⌘E` hands it off
   to your configured external editor.
2. **Standard, Parseable Markdown + Local HTML.** Built on CommonMark + GFM (`cmark-gfm` via
   `swift-markdown`) and real YAML (`Yams`), plus sandboxed rendering for local `.html` artifacts.
3. **Repository- and Git-Native.** The filesystem directory / git repo is the unit of scope. Folio
   respects `.gitignore` (while still opening any ignored file directly on demand), surfaces
   uncommitted and recent changes, switches across sibling `git worktree`s, and highlights inline
   rendered diffs (`HEAD`, `HEAD~1`, or since you last viewed a doc). Never takes `.git/index.lock`.
4. **Frictionless Read → Agent-Session Loop.** Reading is reviewing. Folio stays a pure reader
   without inventing a separate comment database; instead, extracting exact `path (§ Heading, Lstart–Lend)`
   citations (`⇧⌘C`) and previewing referenced repo code (`file:line`) take one keystroke.
5. **Fast, Native, Private, Offline.** Native macOS chrome (windows, tabs, palettes, shortcuts,
   gestures) over a persistent local `WKWebView` canvas with bundled offline assets. No account, no
   telemetry, no unrequested network calls (remote images remain opt-in).

---

## Explicit Non-Goals

- Being a Markdown editor or competing with Cursor / VS Code / Zed / Obsidian for authoring.
- Implementing Obsidian PKM features (graph view, daily notes, templates, transclusion, properties
  editing, rename-link rewriting).
- Owning a proprietary sync database or modifying files on disk.

---

## Future Track: Mobile Access (Phone / iPad)

Making Folio genuinely useful on a phone is primarily a **repository data/sync problem**, not a
rendering problem (iCloud Drive folder pickers don't fit git repos and agent worktrees).

The V2 codebase keeps a clean `DocumentSource` boundary separated from the `swift-markdown` →
HTML/CSS renderer so a future mobile companion can read live repos over a private transport (e.g. a
Tailscale-served repo daemon on a Mac mini or a git-sync cache) and reuse the exact same `WKWebView`
document renderer.
