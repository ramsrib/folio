import AppKit
import Foundation
import SwiftUI
import Testing
import WebKit
@testable import Folio

/// Real WKWebView layout-invariant checks + optional PNG snapshot capture
/// (`FOLIO_WRITE_SNAPSHOTS=1` / `make visual`). Catches CSS regressions like
/// visible closed drawers, horizontal overflow, broken find-in-tables, and
/// out-of-column selection bleed automatically during `swift test`.
@MainActor
@Suite("Visual layout invariants", .serialized)
struct VisualLayoutTests {
    private static let sampleDoc = """
    ---
    slug: gateway-replacement
    title: Gateway Replacement Proposal
    status: draft
    visibility: internal only
    last_updated: 2026-12-16
    linear: https://linear.app/acme/issue/ENG-142
    tags: [gateway, networking]
    related:
      - ../projects/gateway-poc/README.md
      - ../projects/gateway-poc/architecture.md
      - ../projects/gateway-poc/operational-baseline.md
      - ../projects/gateway-poc/security-cve-audit.md
    ---

    # Gateway and Networking Layer Evolution

    > Personal exploration. Not announced. Nothing from this doc goes to Linear or Slack.

    ## Purpose

    Align on the target architecture for our networking layer using `Envoy 1.35.13`, `CVE-2026-73550`, and `edge-proxy` as we scale toward isolated cells and simpler deployments.

    1. **Security exposure.** All production backends run `1.35.13` and `privileged: true` pods.
    2. **Operational noise.** Weekly rollouts trigger Envoy listener updates and `cgo` `.so` panics.
    3. **Heavy complexity.** Dedicated networking clusters and `apiserver` StatefulSets create drag.

    ## Options compared

    | Dimension | Path 1: Envoy Gateway | Path 2: Hybrid | **Path 3a: Go on Fargate** | Path 3b: Sidecar |
    | :--- | :--- | :--- | :--- | :--- |
    | **1,800 rps p99** | `388.4 ms` | `388.4 ms` | **`16.0 ms`** | `31.3 ms` |
    | **Front Door CPU** | `2,032m` | `2,032m` | **`603m` avg / `798m` peak** | `750m` avg |
    | **Custom Envoy patches** | 3 JSONPath patches | 3 JSONPath patches | **Zero patches** | Header smuggling guards |

    ```sql
    SELECT service, count(*) AS alerts FROM service_incidents WHERE year = 2026 GROUP BY 1;
    ```
    """

    private static let sampleBacklinks: [MarkdownHTMLRenderer.BacklinkItem] = [
        .init(sourceName: "gateway-poc", relativePath: "docs/projects/gateway-poc/README.md",
              context: "Active next: review draft team proposal in gateway-replacement.md."),
        .init(sourceName: "decisions", relativePath: "docs/projects/gateway-poc/decisions.md",
              context: "Adopted Path 3a as recommended architecture."),
    ]

    private static var snapshotDir: URL? {
        guard ProcessInfo.processInfo.environment["FOLIO_WRITE_SNAPSHOTS"] == "1" else { return nil }
        let path = ProcessInfo.processInfo.environment["FOLIO_SNAPSHOT_DIR"]
            ?? (FileManager.default.currentDirectoryPath + "/build/visual")
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        private var continuation: CheckedContinuation<Void, Never>?
        func wait(in webView: WKWebView) async {
            await withCheckedContinuation { cont in
                self.continuation = cont
            }
        }
        private func finish() {
            continuation?.resume()
            continuation = nil
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish() }
    }

    private func makeHost(theme: AppTheme, markdown: String = sampleDoc,
                          diff: MarkdownHTMLRenderer.DiffOverlay? = nil) async throws -> (NSWindow, WKWebView) {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")

        let rect = NSRect(x: 0, y: 0, width: 1020, height: 760)
        let webView = WKWebView(frame: rect, configuration: config)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.backgroundColor = theme == .paper ? NSColor(red: 250/255, green: 245/255, blue: 230/255, alpha: 1) : .windowBackgroundColor

        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter

        let shell = """
        <!doctype html>
        <html data-theme="\(theme.rawValue)">
        <head>
        <meta charset="utf-8">
        <link rel="stylesheet" href="folio-asset://web/folio.css">
        </head>
        <body>
        <div id="folio-shell"><article id="folio-root"></article></div>
        <script src="folio-asset://web/folio.js"></script>
        </body>
        </html>
        """
        webView.loadHTMLString(shell, baseURL: URL(string: "folio-asset://web/"))
        await waiter.wait(in: webView)

        let rendered = MarkdownHTMLRenderer.render(
            markdown,
            options: .init(loadRemoteImages: false, diffOverlay: diff, backlinks: Self.sampleBacklinks)
        )
        let payload: [String: Any] = ["html": rendered.html, "hasMermaid": false, "preserveScroll": false]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let json = try #require(String(data: jsonData, encoding: .utf8))
        _ = try await webView.evaluateJavaScript("window.Folio.setDocument(\(json));")
        // Allow one layout frame to settle.
        try await Task.sleep(for: .milliseconds(80))
        return (window, webView)
    }

    private func saveSnapshot(_ webView: WKWebView, named filename: String) async throws {
        guard let dir = Self.snapshotDir else { return }
        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = webView.bounds
        let image = try await webView.takeSnapshot(configuration: snapConfig)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        try png.write(to: dir.appendingPathComponent(filename))
    }

    @Test("Closed frontmatter drawers take zero height, H1 sits near the top, and wide tables don't overflow the viewport")
    func layoutInvariants() async throws {
        let (window, webView) = try await makeHost(theme: .paper)
        defer { window.orderOut(nil) }

        let metrics = try #require(try await webView.evaluateJavaScript("""
        (() => {
          const drawers = Array.from(document.querySelectorAll('.fm-drawer'));
          const closedHeights = drawers.map(d => d.getBoundingClientRect().height);
          const h1Top = document.querySelector('#folio-root h1')?.getBoundingClientRect().top ?? 9999;
          const overflow = document.documentElement.scrollWidth - window.innerWidth;
          const backlinks = document.getElementById('folio-backlinks');
          const rootLeft = document.getElementById('folio-root').getBoundingClientRect().left;
          const olItemLeft = document.querySelector('#folio-root ol li')?.getBoundingClientRect().left ?? 0;
          const olClearance = olItemLeft - rootLeft;
          const factsRect = document.querySelector('.fm-facts')?.getBoundingClientRect();
          const actionsRect = document.querySelector('.fm-actions')?.getBoundingClientRect();
          const factsLeftOfActions = !!(factsRect && actionsRect && factsRect.right < actionsRect.left && Math.abs(factsRect.top - actionsRect.top) < 6);
          return { closedHeights, h1Top, overflow, hasBacklinks: !!backlinks, olClearance, factsLeftOfActions };
        })()
        """) as? [String: Any])

        // Regression check: closed drawers must take 0px (never render empty bordered pills!)
        let closedHeights = try #require(metrics["closedHeights"] as? [Double])
        #expect(closedHeights.count == 2)
        #expect(closedHeights.allSatisfy { $0 == 0 }, "Closed drawers rendered visible boxes: \(closedHeights)")

        // Static facts stay anchored left while dynamic links & disclosures group to the right
        #expect(metrics["factsLeftOfActions"] as? Bool == true)

        // H1 must land high above the fold (not pushed down by expanded frontmatter)
        let h1Top = try #require(metrics["h1Top"] as? Double)
        #expect(h1Top < 130, "H1 top was \(h1Top)px; expected < 130px")

        // Ordered list markers must have enough left gutter (>= 28px) so digits never clip
        let olClearance = try #require(metrics["olClearance"] as? Double)
        #expect(olClearance >= 28, "Ordered list left gutter too narrow: \(olClearance)px")

        // Wide GFM table must scroll inside .table-wrap, never overflowing the viewport
        let overflow = try #require(metrics["overflow"] as? Double)
        #expect(overflow <= 1, "Horizontal viewport overflow: \(overflow)px")

        // Backlinks live inline at the end of the document, not floating over prose
        #expect(metrics["hasBacklinks"] as? Bool == true)

        try await saveSnapshot(webView, named: "paper-default.png")

        // Toggle Related drawer open -> must expand to > 0 while Properties stays 0
        let toggleMetrics = try #require(try await webView.evaluateJavaScript("""
        (() => {
          document.querySelector('[data-toggle-panel="fm-panel-related"]').click();
          const relH = document.getElementById('fm-panel-related').getBoundingClientRect().height;
          const propH = document.getElementById('fm-panel-props').getBoundingClientRect().height;
          return { relH, propH };
        })()
        """) as? [String: Any])
        #expect((toggleMetrics["relH"] as? Double ?? 0) > 20)
        #expect((toggleMetrics["propH"] as? Double ?? -1) == 0)

        try await saveSnapshot(webView, named: "paper-related-open.png")
    }

    @Test("Text selection stays strictly within the reading column and find reaches tables & collapsed properties")
    func selectionAndFindInvariants() async throws {
        let (window, webView) = try await makeHost(theme: .paper)
        defer { window.orderOut(nil) }

        // Select the Purpose paragraph and confirm its bounding rects stay inside #folio-root
        let selCheck = try #require(try await webView.evaluateJavaScript("""
        (() => {
          const p = document.querySelector('#folio-root p');
          const r = document.createRange();
          r.selectNodeContents(p);
          const sel = window.getSelection();
          sel.removeAllRanges();
          sel.addRange(r);
          const selRect = r.getBoundingClientRect();
          const rootRect = document.getElementById('folio-root').getBoundingClientRect();
          return {
            selLeft: selRect.left, selRight: selRect.right,
            rootLeft: rootRect.left, rootRight: rootRect.right
          };
        })()
        """) as? [String: Any])
        let selLeft = try #require(selCheck["selLeft"] as? Double)
        let selRight = try #require(selCheck["selRight"] as? Double)
        let rootLeft = try #require(selCheck["rootLeft"] as? Double)
        let rootRight = try #require(selCheck["rootRight"] as? Double)
        #expect(selLeft >= rootLeft - 1)
        #expect(selRight <= rootRight + 1)

        try await saveSnapshot(webView, named: "paper-selection.png")

        // Find inside a GFM table cell
        let tableFind = try #require(try await webView.evaluateJavaScript("""
        (() => {
          window.Folio.find('388.4 ms', false, 0);
          return document.querySelectorAll('mark.folio-find').length;
        })()
        """) as? Int)
        #expect(tableFind == 2)

        // Find inside collapsed YAML properties -> must auto-open the properties drawer!
        let propFind = try #require(try await webView.evaluateJavaScript("""
        (() => {
          window.Folio.find('gateway-replacement', false, 0);
          return {
            hits: document.querySelectorAll('mark.folio-find').length,
            propsOpen: document.getElementById('fm-panel-props').open
          };
        })()
        """) as? [String: Any])
        #expect((propFind["hits"] as? Int ?? 0) >= 1)
        #expect(propFind["propsOpen"] as? Bool == true)
    }

    @Test("Dark, Light, and Inline Diff views render cleanly without overflow")
    func themesAndDiffSnapshots() async throws {
        for theme in [AppTheme.light, AppTheme.dark] {
            let (window, webView) = try await makeHost(theme: theme)
            defer { window.orderOut(nil) }
            let overflow = try #require(try await webView.evaluateJavaScript(
                "document.documentElement.scrollWidth - window.innerWidth") as? Double)
            #expect(overflow <= 1)
            try await saveSnapshot(webView, named: "\(theme.rawValue)-default.png")
        }

        let oldDoc = Self.sampleDoc.replacingOccurrences(of: "isolated cells", with: "legacy clusters")
        let diff = DocumentDiff.compute(baseline: oldDoc, current: Self.sampleDoc)
        let (window, webView) = try await makeHost(theme: .paper, diff: diff.overlay)
        defer { window.orderOut(nil) }
        let addedBlocks = try #require(try await webView.evaluateJavaScript(
            "document.querySelectorAll('.folio-diff-added').length") as? Int)
        #expect(addedBlocks >= 1)
        try await saveSnapshot(webView, named: "paper-diff.png")
    }

    private func snapshotSwiftUIView<V: View>(_ view: V, size: NSSize, theme: AppTheme,
                                              appearance: NSAppearance.Name, filename: String) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: appearance)

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.isOpaque = false
        window.backgroundColor = theme == .paper
            ? NSColor(red: 250/255, green: 245/255, blue: 230/255, alpha: 1)
            : (appearance == .darkAqua ? NSColor(white: 0.12, alpha: 1) : .windowBackgroundColor)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 100)
        #expect(host.fittingSize.height > 30)

        guard let dir = Self.snapshotDir else { return }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try png.write(to: dir.appendingPathComponent(filename))
    }

    @Test("Settings and Keyboard Shortcuts modals render cleanly in Paper and Dark themes")
    func modalDesignSnapshots() throws {
        let prevTheme = UserDefaults.standard.object(forKey: FolioDefaults.theme.key)
        let prevRecents = UserDefaults.standard.object(forKey: FolioDefaults.recentVaults.key)
        defer {
            if let prevTheme { UserDefaults.standard.set(prevTheme, forKey: FolioDefaults.theme.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.theme.key) }
            if let prevRecents { UserDefaults.standard.set(prevRecents, forKey: FolioDefaults.recentVaults.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.recentVaults.key) }
        }

        let settings = AppSettings()
        let ui = UIState()

        // Paper theme (Light)
        settings.theme = .paper
        for (pane, name) in [
            (SettingsView.Pane.appearance, "settings-appearance-paper.png"),
            (SettingsView.Pane.general, "settings-general-paper.png"),
        ] {
            let root = ZStack {
                Color(red: 245/255, green: 237/255, blue: 214/255)
                SettingsView(initialPane: pane)
            }
            .environmentObject(settings)
            .environmentObject(ui)
            .preferredColorScheme(.light)
            try snapshotSwiftUIView(root, size: NSSize(width: 780, height: 600),
                                    theme: .paper, appearance: .aqua, filename: name)
        }

        let shortcutsPaper = ZStack {
            Color(red: 245/255, green: 237/255, blue: 214/255)
            ShortcutsView()
        }
        .environmentObject(settings)
        .environmentObject(ui)
        .preferredColorScheme(.light)
        try snapshotSwiftUIView(shortcutsPaper, size: NSSize(width: 820, height: 660),
                                theme: .paper, appearance: .aqua, filename: "shortcuts-paper.png")

        // Dark theme
        settings.theme = .dark
        let settingsDark = ZStack {
            Color(white: 0.10)
            SettingsView(initialPane: .appearance)
        }
        .environmentObject(settings)
        .environmentObject(ui)
        .preferredColorScheme(.dark)
        try snapshotSwiftUIView(settingsDark, size: NSSize(width: 780, height: 600),
                                theme: .dark, appearance: .darkAqua, filename: "settings-appearance-dark.png")

        let shortcutsDark = ZStack {
            Color(white: 0.10)
            ShortcutsView()
        }
        .environmentObject(settings)
        .environmentObject(ui)
        .preferredColorScheme(.dark)
        try snapshotSwiftUIView(shortcutsDark, size: NSSize(width: 820, height: 660),
                                theme: .dark, appearance: .darkAqua, filename: "shortcuts-dark.png")
    }

    @Test("All palettes, find bar, and full window chrome render cleanly")
    func paletteAndChromeSnapshots() throws {
        let prevTheme = UserDefaults.standard.object(forKey: FolioDefaults.theme.key)
        let prevRecents = UserDefaults.standard.object(forKey: FolioDefaults.recentVaults.key)
        defer {
            if let prevTheme { UserDefaults.standard.set(prevTheme, forKey: FolioDefaults.theme.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.theme.key) }
            if let prevRecents { UserDefaults.standard.set(prevRecents, forKey: FolioDefaults.recentVaults.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.recentVaults.key) }
        }

        let tempParent = FileManager.default.temporaryDirectory.appendingPathComponent("folio-snap-\(UUID().uuidString)")
        let repoRoot = tempParent.appendingPathComponent("acme-docs")
        defer { try? FileManager.default.removeItem(at: tempParent) }
        let notes: [String: String] = [
            "docs/proposals/2026-12-11-gateway-replacement.md": Self.sampleDoc,
            "docs/projects/gateway-poc/README.md": "---\nstatus: active\ntags: [gateway, poc, envoy]\n---\n# Gateway POC\nBenchmarking Envoy vs Go proxy.\n",
            "docs/projects/gateway-poc/architecture.md": "---\nstatus: in-progress\ntags: [gateway, architecture]\n---\n# Architecture\nCell isolation topology.\n",
            "docs/runbooks/app-login-rollout.md": "---\nstatus: active\ntags: [runbook, auth]\n---\n# App Login Rollout\nStep-by-step rollout.\n",
            "docs/exploration/2026-09-16-gateway-exit.md": "---\nstatus: draft\ntags: [gateway, networking, strategy]\n---\n# Gateway Exit\nOwning the edge API gateway.\n",
        ]
        for (path, text) in notes {
            let url = repoRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let store = VaultStore(vault: repoRoot)
        store.start()

        let gatewayURL = try #require(store.files.first { $0.relativePath == "docs/proposals/2026-12-11-gateway-replacement.md" }?.id)
        let pocURL = try #require(store.files.first { $0.relativePath == "docs/projects/gateway-poc/README.md" }?.id)
        let exitURL = try #require(store.files.first { $0.relativePath == "docs/exploration/2026-09-16-gateway-exit.md" }?.id)
        store.select(pocURL, inNewTab: true)
        store.select(exitURL, inNewTab: true)
        store.select(gatewayURL, inNewTab: true)

        let settings = AppSettings()
        let ui = UIState()
        settings.theme = .paper
        let paperBG = Color(red: 245/255, green: 237/255, blue: 214/255)

        func snap<V: View>(_ inner: V, size: NSSize, bg: Color, theme: AppTheme,
                           appearance: NSAppearance.Name, scheme: ColorScheme, file: String) throws {
            let wrapped = ZStack { bg; inner }
                .environmentObject(store)
                .environmentObject(settings)
                .environmentObject(ui)
                .preferredColorScheme(scheme)
            try snapshotSwiftUIView(wrapped, size: size, theme: theme, appearance: appearance, filename: file)
        }

        try snap(QuickSwitcherView(), size: NSSize(width: 700, height: 540),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "quick-switcher-paper.png")
        try snap(CommandPaletteView(), size: NSSize(width: 700, height: 540),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "command-palette-paper.png")
        try snap(SearchPaletteView(), size: NSSize(width: 800, height: 620),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "search-palette-paper.png")
        try snap(TagsView(), size: NSSize(width: 700, height: 540),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "tags-paper.png")
        try snap(VaultSwitcherView(), size: NSSize(width: 700, height: 540),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "vault-switcher-paper.png")

        let find = FindModel()
        find.open()
        find.query = "Envoy"
        find.total = 4
        find.current = 1
        try snap(FindBar(find: find).frame(width: 560), size: NSSize(width: 640, height: 120),
                 bg: paperBG, theme: .paper, appearance: .aqua, scheme: .light, file: "find-bar-paper.png")

        // Full window chrome (sidebar + titlebar + tabs + toolbar + footer)
        try snap(ContentView().frame(width: 1120, height: 720), size: NSSize(width: 1120, height: 720),
                 bg: Color(red: 250/255, green: 245/255, blue: 230/255),
                 theme: .paper, appearance: .aqua, scheme: .light, file: "app-chrome-paper.png")

        settings.theme = .dark
        try snap(ContentView().frame(width: 1120, height: 720), size: NSSize(width: 1120, height: 720),
                 bg: Color(white: 0.11),
                 theme: .dark, appearance: .darkAqua, scheme: .dark, file: "app-chrome-dark.png")
    }

    @Test("Full real document paginated capture when FOLIO_FULL_DOC_PATH is set")
    func fullDocumentCapture() async throws {
        guard let docPath = ProcessInfo.processInfo.environment["FOLIO_FULL_DOC_PATH"],
              !docPath.isEmpty,
              let dir = Self.snapshotDir else { return }
        let docURL = URL(fileURLWithPath: docPath)
        let markdown = try String(contentsOf: docURL, encoding: .utf8)

        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")

        let viewportW: CGFloat = 1060
        let viewportH: CGFloat = 900
        let rect = NSRect(x: 0, y: 0, width: viewportW, height: viewportH)
        let webView = WKWebView(frame: rect, configuration: config)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.backgroundColor = NSColor(red: 250/255, green: 245/255, blue: 230/255, alpha: 1)
        defer { window.orderOut(nil) }

        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        let shell = """
        <!doctype html>
        <html data-theme="paper">
        <head>
        <meta charset="utf-8">
        <link rel="stylesheet" href="folio-asset://web/folio.css">
        </head>
        <body>
        <div id="folio-shell"><article id="folio-root"></article></div>
        <script src="folio-asset://web/mermaid.min.js"></script>
        <script src="folio-asset://web/folio.js"></script>
        </body>
        </html>
        """
        webView.loadHTMLString(shell, baseURL: URL(string: "folio-asset://web/"))
        await waiter.wait(in: webView)

        let rendered = MarkdownHTMLRenderer.render(
            markdown,
            options: .init(loadRemoteImages: false, backlinks: [])
        )
        let payload: [String: Any] = ["html": rendered.html, "hasMermaid": rendered.hasMermaid, "preserveScroll": false]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let json = try #require(String(data: jsonData, encoding: .utf8))
        _ = try await webView.evaluateJavaScript("window.Folio.setDocument(\(json));")
        try await Task.sleep(for: .milliseconds(250))

        // Remove stale full-doc pages before writing fresh ones
        if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for u in existing where u.lastPathComponent.hasPrefix("full-doc-page-") {
                try? FileManager.default.removeItem(at: u)
            }
        }

        let scrollHeight = try #require(try await webView.evaluateJavaScript("document.documentElement.scrollHeight") as? Double)
        let step: Double = 850
        var y: Double = 0
        var page = 1
        while y < scrollHeight && page <= 20 {
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, \(Int(y)));")
            try await Task.sleep(for: .milliseconds(80))
            try await saveSnapshot(webView, named: String(format: "full-doc-page-%02d.png", page))
            if y + Double(viewportH) >= scrollHeight { break }
            y += step
            page += 1
        }
    }

    @Test("Mermaid diagrams render as real SVG under Folio CSP and local HTML artifacts render cleanly")
    func mermaidAndHTMLSnapshots() async throws {
        _ = NSApplication.shared
        let mermaidDoc = """
        # Architecture Diagrams

        ## Traffic Flow

        ```mermaid
        flowchart LR
            Client([Client]) --> CF[Edge Shield<br/>Cloudflare]
            CF --> FD[Regional Front Door<br/>ALB + Go on Fargate]
            FD --> API[Backend API ALB]
            FD --> WS[Call Router NLB]
            WS --> Worker[Call Worker Pod]
        ```

        ## Call Handshake

        ```mermaid
        sequenceDiagram
            participant C as Caller
            participant R as Call Router
            participant V as Valkey
            participant W as Worker Pod
            C->>R: WebSocket Upgrade
            R->>V: Lookup callId
            V-->>R: Worker IP :10081
            R->>W: Proxy Audio Stream
        ```
        """

        for theme in [AppTheme.paper, AppTheme.dark] {
            let config = WKWebViewConfiguration()
            config.writingToolsBehavior = .none
            config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")

            let rect = NSRect(x: 0, y: 0, width: 1020, height: 820)
            let webView = WKWebView(frame: rect, configuration: config)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
            window.contentView = webView
            window.backgroundColor = theme == .paper
                ? NSColor(red: 250/255, green: 245/255, blue: 230/255, alpha: 1)
                : NSColor(white: 0.12, alpha: 1)
            defer { window.orderOut(nil) }

            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            let csp = "default-src 'none'; style-src folio-asset: 'unsafe-inline'; script-src folio-asset:; img-src folio-file: data:; font-src folio-asset: data:;"
            let shell = """
            <!doctype html>
            <html data-theme="\(theme.rawValue)">
            <head>
            <meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <link rel="stylesheet" href="folio-asset://web/folio.css">
            </head>
            <body>
            <div id="folio-shell"><article id="folio-root"></article></div>
            <script src="folio-asset://web/mermaid.min.js"></script>
            <script src="folio-asset://web/folio.js"></script>
            </body>
            </html>
            """
            webView.loadHTMLString(shell, baseURL: URL(string: "folio-asset://web/"))
            await waiter.wait(in: webView)

            let rendered = MarkdownHTMLRenderer.render(mermaidDoc, options: .init(loadRemoteImages: false))
            #expect(rendered.hasMermaid)
            let payload: [String: Any] = ["html": rendered.html, "hasMermaid": true, "preserveScroll": false]
            let json = try #require(String(data: JSONSerialization.data(withJSONObject: payload), encoding: .utf8))
            _ = try await webView.evaluateJavaScript("window.Folio.setDocument(\(json));")

            var svgCount = 0
            for _ in 0..<30 {
                svgCount = (try? await webView.evaluateJavaScript("document.querySelectorAll('pre.mermaid svg').length") as? Int) ?? 0
                if svgCount == 2 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(svgCount == 2, "Expected 2 rendered Mermaid SVGs under Folio CSP, got \(svgCount)")
            try await saveSnapshot(webView, named: "mermaid-\(theme.rawValue).png")
        }

        // Local HTML artifact check — deliberately omits <meta charset="utf-8"> to test UTF-8 decoding
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("folio-html-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let htmlURL = tempDir.appendingPathComponent("deck.html")
        try """
        <style>body { font-family: -apple-system, sans-serif; background: #10141a; color: #eef1f4; padding: 56px; }</style>
        <p style="color:#46b8c4;letter-spacing:.08em;font-size:12px">ARCHITECTURE · P0 TRACK · FOR REVIEW</p>
        <h1 style="font-size:44px">Gateway Migration Deck</h1>
        <p style="font-size:18px;color:#b7bfca">Edge → Regional Front Door → Backend Services</p>
        """.write(to: htmlURL, atomically: true, encoding: .utf8)

        let htmlConfig = WKWebViewConfiguration()
        htmlConfig.websiteDataStore = .nonPersistent()
        let htmlRect = NSRect(x: 0, y: 0, width: 1120, height: 740)
        let htmlView = WKWebView(frame: htmlRect, configuration: htmlConfig)
        let htmlWindow = NSWindow(contentRect: htmlRect, styleMask: [.borderless], backing: .buffered, defer: false)
        htmlWindow.contentView = htmlView
        defer { htmlWindow.orderOut(nil) }

        let htmlWaiter = LoadWaiter()
        htmlView.navigationDelegate = htmlWaiter
        LocalHTMLArtifactView.Coordinator.loadLocalHTML(htmlURL, accessRoot: htmlURL.deletingLastPathComponent(), into: htmlView)
        await htmlWaiter.wait(in: htmlView)
        try await Task.sleep(for: .milliseconds(200))

        let bodyText = try #require(try await htmlView.evaluateJavaScript("document.body.innerText") as? String)
        #expect(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).count > 10)
        // Regression check: agent-authored HTML lacking <meta charset="utf-8"> must never decode as Latin-1 mojibake
        #expect(!bodyText.contains("Â·"), "HTML decoded as Latin-1 mojibake instead of UTF-8")
        #expect(!bodyText.contains("â†’"), "HTML arrows decoded as Latin-1 mojibake instead of UTF-8")
        try await saveSnapshot(htmlView, named: "html-artifact.png")
    }
}
