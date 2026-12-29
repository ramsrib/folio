import Foundation
import Testing
@testable import Folio

@Suite("Markdown HTML renderer")
struct MarkdownHTMLRendererTests {
    @Test("YAML frontmatter renders active metadata pills, related chips, and searchable properties")
    func activeFrontmatter() {
        let md = """
        ---
        title: Gateway Replacement
        status: draft
        visibility: internal only
        last_updated: 2026-12-16
        linear: https://linear.app/acme/issue/ENG-142
        tags: [gateway, networking]
        related:
          - ../projects/gateway-poc/README.md
          - ../projects/gateway-poc/architecture.md
        ---

        # Overview

        Body prose.
        """
        let res = MarkdownHTMLRenderer.render(md)
        #expect(res.frontmatter.status == "draft")
        #expect(res.frontmatter.visibility == "internal only")
        #expect(res.frontmatter.relatedPaths == [
            "../projects/gateway-poc/README.md",
            "../projects/gateway-poc/architecture.md",
        ])
        #expect(res.frontmatter.externalLinks.map(\.label) == ["ENG-142"])
        #expect(res.html.contains("fm-status-amber"))
        #expect(res.html.contains("fm-visibility-internal"))
        #expect(res.html.contains("ENG-142<svg class=\"fm-ext-arrow\""))
        #expect(res.html.contains("gateway-poc/README"))
        #expect(res.html.contains("folio://local?target="))
        // Body heading line numbers account for the 11-line frontmatter block!
        #expect(res.headings.first?.line == 13)
        #expect(res.html.contains("data-line-start=\"13\""))
    }

    @Test("GFM tables wrap in a scrollable container with alignment and inline links")
    func gfmTables() {
        let md = """
        | Component | Latency | Notes |
        | :--- | ---: | :---: |
        | **Front Door** | `4.0 ms` | [spec](spec.md) |
        """
        let res = MarkdownHTMLRenderer.render(md)
        #expect(res.html.contains("<div class=\"table-wrap\""))
        #expect(res.html.contains("style=\"text-align:right\""))
        #expect(res.html.contains("<strong>Front Door</strong>"))
        #expect(res.html.contains("4.0 ms</code>"))
        #expect(res.html.contains("folio://local?target=spec.md"))
    }

    @Test("Mermaid blocks, SQL/diff syntax highlighting, and ASCII box diagrams render cleanly")
    func codeBlocks() {
        let md = """
        ```mermaid
        flowchart LR
            A --> B
        ```

        ```sql
        SELECT id FROM calls WHERE status = 'ok';
        ```

        ```
        ┌────────┐
        │ Client │
        └────────┘
        ```

        ```
        Client -> ALB -> Go proxy (private in VPC)
               |
               v
          Backend pods (public :9443)
        ```
        """
        let res = MarkdownHTMLRenderer.render(md)
        #expect(res.hasMermaid)
        #expect(res.html.contains("<pre class=\"mermaid\">"))
        #expect(res.html.contains("<span class=\"tok-keyword\">SELECT</span>"))
        #expect(res.html.contains("<span class=\"tok-string\">'ok'</span>"))
        #expect(res.html.contains("class=\"ascii-diagram\""))
        // Unlabeled ASCII diagrams must never get heuristic syntax coloring on words like `in`/`private`/`public`
        #expect(!res.html.contains("<span class=\"tok-keyword\">private</span>"))
        #expect(!res.html.contains("<span class=\"tok-keyword\">in</span>"))
    }

    @Test("Raw HTML is sanitized: safe details/kbd stay, script and onclick are stripped")
    func htmlSanitization() {
        let md = """
        <details><summary>More</summary>Press <kbd>⌘K</kbd></details>

        <script>alert(1)</script>
        <a href="javascript:evil()" onclick="steal()">bad</a>
        """
        let res = MarkdownHTMLRenderer.render(md)
        #expect(res.html.contains("<details><summary>More</summary>"))
        #expect(res.html.contains("<kbd>⌘K</kbd>"))
        #expect(!res.html.contains("<script>"))
        #expect(!res.html.contains("onclick"))
        #expect(!res.html.contains("javascript:evil"))
    }

    @Test("Remote images respect opt-out and footnotes link back and forth")
    func imagesAndFootnotes() {
        let md = """
        ![diagram](https://example.com/a.png)

        Claim with citation[^1].

        [^1]: Verified in staging.
        """
        let blocked = MarkdownHTMLRenderer.render(md, options: .init(loadRemoteImages: false))
        #expect(blocked.html.contains("remote-img-blocked"))
        #expect(!blocked.html.contains("<img src=\"https://example.com/a.png\""))
        #expect(blocked.html.contains("href=\"#fn-1\""))
        #expect(blocked.html.contains("id=\"fn-1\""))

        let allowed = MarkdownHTMLRenderer.render(md, options: .init(loadRemoteImages: true))
        #expect(allowed.html.contains("<img src=\"https://example.com/a.png\""))
    }

    @Test("Inline code references resolve real repo files and line numbers")
    func clickableRepoCodeRefs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folio-coderef-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try "#!/bin/sh\necho hi\n".write(to: scripts.appendingPathComponent("deploy.sh"),
                                         atomically: true, encoding: .utf8)

        let md = "Run `scripts/deploy.sh:2` and ignore `missing/nope.ts:9`."
        let res = MarkdownHTMLRenderer.render(md, options: .init(repoRoot: root))
        #expect(res.html.contains("class=\"code-ref\""))
        #expect(res.html.contains("folio://code-ref?"))
        #expect(res.html.contains("line=2"))
        #expect(!res.html.contains("missing/nope.ts\""))
    }

    @Test("QuoteReference formats clean agent-ready citations")
    func quoteReferenceFormatting() {
        let ref = QuoteReference(text: "Line one\nLine two", lineStart: 42, lineEnd: 48, heading: "Target architecture")
        let formatted = ref.formatted(relativePath: "docs/proposals/gateway.md")
        #expect(formatted == """
        `docs/proposals/gateway.md` (§ Target architecture, L42–48):
        > Line one
        > Line two
        """)
    }

    @MainActor
    @Test("Standard relative Markdown links and frontmatter related entries create backlinks")
    func standardMarkdownAndRelatedBacklinks() throws {
        let fixture = try VaultFixture([
            "docs/target.md": "# Target\n",
            "docs/from-md.md": "See [target](target.md) for details.\n",
            "docs/from-fm.md": "---\nrelated:\n  - target.md\n---\n# Proposal\n",
        ])
        defer { fixture.remove() }
        let target = try fixture.note("docs/target.md")
        fixture.store.select(target)
        let sources = Set(fixture.store.backlinks.map(\.sourceName))
        #expect(sources == ["from-md", "from-fm"])
    }

    @MainActor
    @Test("Local HTML artifacts are indexed and routable via folio:// links")
    func htmlArtifactsSupported() throws {
        let fixture = try VaultFixture([
            "deck.html": "<!doctype html><html><body><h1>Deck</h1></body></html>",
            "notes.md": "Open [the deck](deck.html).",
        ])
        defer { fixture.remove() }
        let deck = try fixture.note("deck.html")
        #expect(VaultStore.isHTML(deck))
        let deepLink = URL(string: "folio://open?file=\(deck.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!
        #expect(VaultResolver.fileTarget(for: deepLink) == deck.standardizedFileURL)
        fixture.store.select(try fixture.note("notes.md"))
        fixture.store.openLocalLink("deck.html")
        #expect(fixture.store.selection == deck)
    }

    @Test("Bundled offline web assets (CSS, JS, Mermaid) are present in the module bundle")
    func bundledWebAssetsExist() throws {
        for name in ["folio.css", "folio.js", "mermaid.min.js"] {
            let url = try #require(FolioAssetSchemeHandler.webResourceURL(named: name))
            let data = try Data(contentsOf: url)
            #expect(!data.isEmpty, "\(name) should be non-empty")
        }
    }

    @Test("Single-tilde approximations stay literal while double-tilde renders strikethrough")
    func singleTildeDoesNotStrikethrough() {
        let md = """
        | Item | Cost |
        | --- | --- |
        | Subtotal | ~$23,000/mo (~$276k/yr) |
        | Savings | ~-$20,600/mo (~$247k/yr saved) |
        | Escaped \\| pipe | ~~deprecated path~~ |

        Line with\u{2028}separator and ~~still struck~~.
        """
        let html = MarkdownHTMLRenderer.render(md).html
        #expect(html.contains("~$23,000/mo (~$276k/yr)"))
        #expect(html.contains("~-$20,600/mo (~$247k/yr saved)"))
        #expect(!html.contains("<del>$23,000"))
        #expect(!html.contains("<del>-$20,600"))
        #expect(html.contains("<del>deprecated path</del>"))
        #expect(html.contains("<del>still struck</del>"))

        // Inline diff of a modified paragraph must preserve unchanged ~~strikethrough~~ on the old side
        let oldDoc = "Keep ~~gone~~ and alpha.\n"
        let newDoc = "Keep ~~gone~~ and beta.\n"
        let diff = DocumentDiff.compute(baseline: oldDoc, current: newDoc)
        let diffHTML = MarkdownHTMLRenderer.render(newDoc, options: .init(diffOverlay: diff.overlay)).html
        #expect(!diffHTML.contains("~gone~"), "Old diff paragraph should keep <del>gone</del>, not degrade to ~gone~")
    }

    @Test("Standalone images render meaningful captions and omit generic/filename alt text")
    func standaloneImageCaptions() {
        let md = """
        ![Architecture Evolution Spectrum: Minimal Change to Full Simplification](https://example.com/spectrum.png)

        ![image](https://example.com/plain.png)

        ![diagram.png](https://example.com/diagram.png)
        """
        let html = MarkdownHTMLRenderer.render(md, options: .init(loadRemoteImages: true)).html
        #expect(html.contains("<figcaption>Architecture Evolution Spectrum: Minimal Change to Full Simplification</figcaption>"))
        #expect(!html.contains("<figcaption>image</figcaption>"))
        #expect(!html.contains("<figcaption>diagram.png</figcaption>"))
    }

    @Test("Local image URLs include an mtime/size cache-buster that changes when the image is overwritten")
    func localImageCacheBustingUpdatesOnOverwrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("folio-img-bust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("chart.png")
        let noteURL = dir.appendingPathComponent("doc.md")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01]).write(to: imgURL)
        let md = "![Chart](chart.png)\n"
        let opts = MarkdownHTMLRenderer.Options(loadRemoteImages: false, noteURL: noteURL, repoRoot: dir)

        let first = MarkdownHTMLRenderer.render(md, options: opts).html
        #expect(first.contains("folio-file://local/"))
        #expect(first.contains("?v="))

        // Overwrite with different content size (and future mtime) as an agent regenerating a chart does
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04, 0x05]).write(to: imgURL)
        let second = MarkdownHTMLRenderer.render(md, options: opts).html
        #expect(second.contains("?v="))
        #expect(first != second, "Overwriting a local image in place must produce a new cache-busted src URL")

        // Symlinked images must hash the target's mtime/size, not the symlink inode itself
        let targetURL = dir.appendingPathComponent("real-chart.png")
        let linkURL = dir.appendingPathComponent("link-chart.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01]).write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        let linkMD = "![Linked](link-chart.png)\n"
        let linkFirst = MarkdownHTMLRenderer.render(linkMD, options: opts).html
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06]).write(to: targetURL)
        let linkSecond = MarkdownHTMLRenderer.render(linkMD, options: opts).html
        #expect(linkFirst != linkSecond, "Overwriting a symlinked image target must bust the cache token")
    }

    @Test("Multiple external links disambiguate colliding labels and render on their own quiet row")
    func multipleExternalLinksDisambiguate() {
        let md = """
        ---
        status: published
        visibility: internal only
        last_updated: 2026-12-28
        notion_url: https://www.notion.so/Main-Doc-111
        notion_appendix_url: https://www.notion.so/Appendix-Doc-222
        ---

        # Doc
        """
        let res = MarkdownHTMLRenderer.render(md)
        #expect(res.frontmatter.externalLinks.map(\.label) == ["Notion", "Notion (Appendix)"])
        #expect(res.html.contains("class=\"fm-links-row\""))
        #expect(res.html.contains("Notion (Appendix)<svg"))

        // Multi-word list keys should not repeat their own words as a qualifier,
        // camelCase keys split cleanly, and trailing slashes inside query/fragment stay distinct.
        let edgeMD = """
        ---
        source_urls:
          - https://example.com/?p=/a/
          - https://example.com/?p=/a
        notionUrl: https://www.notion.so/One-1
        notionAppendixUrl: https://www.notion.so/Two-2
        ---

        # Edge
        """
        let edgeRes = MarkdownHTMLRenderer.render(edgeMD)
        #expect(edgeRes.frontmatter.externalLinks.map(\.label) == [
            "Source Urls",
            "Source Urls 2",
            "Notion",
            "Notion (Appendix)",
        ])
    }
}
