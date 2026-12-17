# Folio — Repo Rules for Agents

- **Run `make test` after every change.** `VisualLayoutTests` runs headless `WKWebView` layout-invariant assertions (zero-height closed drawers, H1 above-the-fold position, zero horizontal overflow, tight text selection inside `#folio-root`, find-in-tables/properties, and diff highlights).
- **Visually inspect UI/CSS changes with `make visual`.** After editing `folio.css`, `folio.js`, `MarkdownHTMLRenderer.swift`, or SwiftUI chrome, run `make visual` and inspect the generated PNGs in `build/visual/` (`paper-default.png`, `paper-related-open.png`, `paper-selection.png`, `paper-diff.png`, `dark-default.png`, `light-default.png`, plus `live-window.png` when Folio is open) before declaring the change done.
- **Keep Folio 100% read-only.** Never add file mutation paths or `.git/index.lock`-taking git commands (`GIT_OPTIONAL_LOCKS=0` is required in `GitRepoService`).
