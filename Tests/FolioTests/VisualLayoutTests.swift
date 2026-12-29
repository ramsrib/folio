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
                          diff: MarkdownHTMLRenderer.DiffOverlay? = nil,
                          width: CGFloat = 1020) async throws -> (NSWindow, WKWebView) {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")

        let rect = NSRect(x: 0, y: 0, width: width, height: 760)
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

    @Test("Masthead stays single-row with zero vertical jump when async backlinks arrive")
    func mastheadStabilityWhenBacklinksArrive() async throws {
        let singleLinkDoc = """
        ---
        slug: gateway-replacement
        title: Gateway Replacement Proposal
        status: published
        visibility: internal only
        last_updated: 2026-12-28
        notion_url: https://www.notion.so/Main-Doc-111
        owner: sri
        team: infra
        quarter: Q4
        priority: P0
        tags: [gateway, networking]
        related:
          - ../projects/gateway-poc/README.md
          - ../projects/gateway-poc/architecture.md
          - ../projects/gateway-poc/operational-baseline.md
          - ../projects/gateway-poc/security-cve-audit.md
        ---

        # Gateway Replacement Proposal
        """

        let multiLinkDoc = singleLinkDoc.replacingOccurrences(
            of: "notion_url: https://www.notion.so/Main-Doc-111",
            with: "notion_url: https://www.notion.so/Main-Doc-111\nnotion_appendix_url: https://www.notion.so/Appendix-Doc-222"
        )

        let cases: [(String, String, CGFloat)] = [
            ("single-link", singleLinkDoc, 1020),
            ("multi-link", multiLinkDoc, 1020),
            ("multi-link-700px", multiLinkDoc, 700),
        ]
        for (label, doc, width) in cases {
            let (window, webView) = try await makeHost(theme: .dark, markdown: doc, width: width)
            defer { window.orderOut(nil) }

            func renderAndMeasure(backlinks: [MarkdownHTMLRenderer.BacklinkItem]) async throws -> (h1Top: Double, singleRow: Bool) {
                let rendered = MarkdownHTMLRenderer.render(
                    doc,
                    options: .init(loadRemoteImages: false, backlinks: backlinks)
                )
                let payload: [String: Any] = ["html": rendered.html, "hasMermaid": false, "preserveScroll": true]
                let jsonData = try JSONSerialization.data(withJSONObject: payload)
                let json = try #require(String(data: jsonData, encoding: .utf8))
                _ = try await webView.evaluateJavaScript("window.Folio.setDocument(\(json));")
                try await Task.sleep(for: .milliseconds(50))
                let res = try #require(try await webView.evaluateJavaScript("""
                (() => {
                  const h1Top = document.querySelector('#folio-root h1')?.getBoundingClientRect().top ?? 9999;
                  const facts = document.querySelector('.fm-facts')?.getBoundingClientRect();
                  const actions = document.querySelector('.fm-actions')?.getBoundingClientRect();
                  const singleRow = !!(facts && actions && facts.right < actions.left && Math.abs(facts.top - actions.top) < 6);
                  return { h1Top, singleRow };
                })()
                """) as? [String: Any])
                return (
                    h1Top: try #require(res["h1Top"] as? Double),
                    singleRow: try #require(res["singleRow"] as? Bool)
                )
            }

            let before = try await renderAndMeasure(backlinks: [])
            let after = try await renderAndMeasure(backlinks: Self.sampleBacklinks)
            if label == "multi-link" {
                try await saveSnapshot(webView, named: "dark-masthead-multilink.png")
            }
            #expect(before.singleRow, "\(label): masthead wrapped before backlinks arrived")
            #expect(after.singleRow, "\(label): masthead wrapped after backlinks arrived")
            #expect(abs(before.h1Top - after.h1Top) < 1.0,
                    "\(label): H1 shifted vertically from \(before.h1Top) to \(after.h1Top) when backlinks arrived")
        }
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
        let prevShowSidebar = UserDefaults.standard.object(forKey: FolioDefaults.showSidebar.key)
        let prevSidebarMode = UserDefaults.standard.object(forKey: FolioDefaults.sidebarMode.key)
        let prevSidebarWidth = UserDefaults.standard.object(forKey: FolioDefaults.sidebarWidth.key)
        defer {
            if let prevTheme { UserDefaults.standard.set(prevTheme, forKey: FolioDefaults.theme.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.theme.key) }
            if let prevRecents { UserDefaults.standard.set(prevRecents, forKey: FolioDefaults.recentVaults.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.recentVaults.key) }
            if let prevShowSidebar { UserDefaults.standard.set(prevShowSidebar, forKey: FolioDefaults.showSidebar.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.showSidebar.key) }
            if let prevSidebarMode { UserDefaults.standard.set(prevSidebarMode, forKey: FolioDefaults.sidebarMode.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.sidebarMode.key) }
            if let prevSidebarWidth { UserDefaults.standard.set(prevSidebarWidth, forKey: FolioDefaults.sidebarWidth.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.sidebarWidth.key) }
        }
        UserDefaults.standard.set(true, forKey: FolioDefaults.showSidebar.key)
        UserDefaults.standard.set("tree", forKey: FolioDefaults.sidebarMode.key)
        UserDefaults.standard.set(280.0, forKey: FolioDefaults.sidebarWidth.key)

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
        let prevShowSidebar = UserDefaults.standard.object(forKey: FolioDefaults.showSidebar.key)
        let prevSidebarMode = UserDefaults.standard.object(forKey: FolioDefaults.sidebarMode.key)
        let prevSidebarWidth = UserDefaults.standard.object(forKey: FolioDefaults.sidebarWidth.key)
        defer {
            if let prevTheme { UserDefaults.standard.set(prevTheme, forKey: FolioDefaults.theme.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.theme.key) }
            if let prevRecents { UserDefaults.standard.set(prevRecents, forKey: FolioDefaults.recentVaults.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.recentVaults.key) }
            if let prevShowSidebar { UserDefaults.standard.set(prevShowSidebar, forKey: FolioDefaults.showSidebar.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.showSidebar.key) }
            if let prevSidebarMode { UserDefaults.standard.set(prevSidebarMode, forKey: FolioDefaults.sidebarMode.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.sidebarMode.key) }
            if let prevSidebarWidth { UserDefaults.standard.set(prevSidebarWidth, forKey: FolioDefaults.sidebarWidth.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.sidebarWidth.key) }
        }
        UserDefaults.standard.set(true, forKey: FolioDefaults.showSidebar.key)
        UserDefaults.standard.set("tree", forKey: FolioDefaults.sidebarMode.key)
        UserDefaults.standard.set(280.0, forKey: FolioDefaults.sidebarWidth.key)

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

    @Test("Sticky table headers wrap without colliding and tables/images stay aligned to the reading column + zoom")
    func tableHeaderWrappingAndUnifiedColumn() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("folio-wide-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a real 1600×680 landscape PNG chart fixture on disk.
        let chartURL = tempDir.appendingPathComponent("benchmark-chart.png")
        let imgW = 1600, imgH = 680
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: imgW, height: imgH, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.99, green: 0.99, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        // Draw 3 simple benchmark cards so visual inspection looks like a real multi-panel chart.
        let cardColors: [CGColor] = [
            CGColor(red: 0.16, green: 0.48, blue: 0.42, alpha: 1),
            CGColor(red: 0.24, green: 0.42, blue: 0.68, alpha: 1),
            CGColor(red: 0.78, green: 0.42, blue: 0.18, alpha: 1),
        ]
        for i in 0..<3 {
            let x = CGFloat(60 + i * 505)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1))
            ctx.fill(CGRect(x: x, y: 60, width: 470, height: 540))
            ctx.setFillColor(cardColors[i])
            ctx.fill(CGRect(x: x + 36, y: 380, width: 320, height: 42))
            ctx.fill(CGRect(x: x + 36, y: 280, width: 220, height: 42))
            ctx.fill(CGRect(x: x + 36, y: 180, width: 380, height: 42))
        }
        let cgImg = try #require(ctx.makeImage())
        let pngData = try #require(NSBitmapImageRep(cgImage: cgImg).representation(using: .png, properties: [:]))
        try pngData.write(to: chartURL)

        let noteURL = tempDir.appendingPathComponent("benchmark.md")
        let markdown = """
        ### Front Door Head-to-Head (Path 3a vs Path 3b vs Path 2)

        ![Live Sandbox Benchmarks (1,800 RPS) and Monthly Layer 2 Spend](benchmark-chart.png)

        | Test / Metric (1,800 rps x 2 min = 216,000 reqs, 100% live) | Path 3a: Single Go Container (Fargate, 3 vCPU, 2 ALB hops) | Path 3b: Stock Envoy + Go ext_authz (Fargate, 3 vCPU) | Path 2: Envoy Gateway EKS (1200m / 500m) |
        | --- | --- | --- | --- |
        | Success / dropped requests | 216,000 / 216,000 (0 dropped) | 216,000 / 216,000 (0 dropped) | 215,910 / 216,000 (90 drops) |
        | p50 / p95 / p99 latency | 3.98 ms / 5.49 ms / 16.04 ms | 5.08 ms / 14.81 ms / 31.34 ms | 9.10 ms / 42.3 ms / 388.4 ms |
        | Total CPU across 3 replicas | 0.60 vCPU avg / 0.80 peak | 0.75 vCPU avg / 1.96 peak | 2.03 vCPU avg / 2.85 peak |
        | Average memory per task / pod | 32.3 MB | 48.3 MB | 186 MB |
        """
        try markdown.write(to: noteURL, atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")
        let fileHandler = FolioLocalFileSchemeHandler()
        fileHandler.allowedRoots = [tempDir]
        config.setURLSchemeHandler(fileHandler, forURLScheme: "folio-file")

        let rect = NSRect(x: 0, y: 0, width: 1200, height: 920)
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
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src folio-asset: 'unsafe-inline'; script-src folio-asset:; img-src folio-file: data:; font-src folio-asset: data:; form-action 'none'; base-uri 'none';">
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
            options: .init(loadRemoteImages: false, noteURL: noteURL, repoRoot: tempDir)
        )
        let payload: [String: Any] = ["html": rendered.html, "hasMermaid": false, "preserveScroll": false]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let json = try #require(String(data: jsonData, encoding: .utf8))
        _ = try await webView.evaluateJavaScript("window.Folio.setDocument(\(json));")

        // Wait for local image to decode and block layout to apply.
        for _ in 0..<30 {
            let loaded = (try? await webView.evaluateJavaScript("(() => { const img = document.querySelector('#folio-root img'); return !!(img && img.complete && img.naturalWidth > 0); })()")) as? Bool ?? false
            if loaded { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(120))

        let metrics = try #require(try await webView.evaluateJavaScript("""
            (() => {
                const root = document.getElementById('folio-root');
                const rootRect = root.getBoundingClientRect();
                const ths = Array.from(document.querySelectorAll('thead th'));
                const th0 = ths[0], th1 = ths[1];
                const r0 = th0.getBoundingClientRect();
                const r1 = th1.getBoundingClientRect();
                const tableOuter = document.querySelector('.table-outer').getBoundingClientRect();
                const fig = document.querySelector('figure.folio-figure');
                const figRect = fig ? fig.getBoundingClientRect() : null;
                const captionText = fig?.querySelector('figcaption')?.textContent?.trim() || '';
                const imgRect = document.querySelector('#folio-root img').getBoundingClientRect();
                return {
                    rootLeft: rootRect.left,
                    rootRight: rootRect.right,
                    rootW: rootRect.width,
                    th0ScrollW: th0.scrollWidth,
                    th0ClientW: th0.clientWidth,
                    th0Right: r0.right,
                    th1Left: r1.left,
                    tableLeft: tableOuter.left,
                    tableRight: tableOuter.right,
                    tableW: tableOuter.width,
                    figW: figRect ? figRect.width : 0,
                    captionText,
                    imgLeft: imgRect.left,
                    imgRight: imgRect.right,
                    imgW: imgRect.width,
                    docOverflow: document.documentElement.scrollWidth - window.innerWidth
                };
            })()
        """) as? [String: Any])

        let rootLeft = try #require(metrics["rootLeft"] as? Double)
        let rootRight = try #require(metrics["rootRight"] as? Double)
        let rootW = try #require(metrics["rootW"] as? Double)
        let th0ScrollW = try #require(metrics["th0ScrollW"] as? Double)
        let th0ClientW = try #require(metrics["th0ClientW"] as? Double)
        let th0Right = try #require(metrics["th0Right"] as? Double)
        let th1Left = try #require(metrics["th1Left"] as? Double)
        let tableLeft = try #require(metrics["tableLeft"] as? Double)
        let tableRight = try #require(metrics["tableRight"] as? Double)
        let tableW = try #require(metrics["tableW"] as? Double)
        let captionText = try #require(metrics["captionText"] as? String)
        let imgLeft = try #require(metrics["imgLeft"] as? Double)
        let imgRight = try #require(metrics["imgRight"] as? Double)
        let renderedImgW = try #require(metrics["imgW"] as? Double)
        let docOverflow = try #require(metrics["docOverflow"] as? Double)

        // 1. Sticky first-column header must wrap cleanly inside its box and never collide with column 2
        #expect(th0ScrollW <= th0ClientW + 1.5, "Sticky <th> overflowed its box: scrollWidth=\(th0ScrollW) clientWidth=\(th0ClientW)")
        #expect(th0Right <= th1Left + 1.5, "Sticky <th> collided with column 2: th0.right=\(th0Right) th1.left=\(th1Left)")
        // 2. Tables and images stay strictly aligned within the unified reading column (no jarring breakout)
        #expect(abs(tableLeft - rootLeft) <= 1.5 && abs(tableRight - rootRight) <= 1.5,
                "Expected table edges (\(tableLeft)...\(tableRight)) to align with reading column (\(rootLeft)...\(rootRight))")
        #expect(abs(tableW - rootW) <= 1.5, "Expected table width (\(tableW)) to match column width (\(rootW))")
        #expect(imgLeft >= rootLeft - 1.5 && imgRight <= rootRight + 1.5,
                "Expected image edges (\(imgLeft)...\(imgRight)) to stay within reading column (\(rootLeft)...\(rootRight))")
        #expect(renderedImgW > rootW * 0.9, "Expected wide chart image to fill the reading column cleanly, got \(renderedImgW) of \(rootW)")
        #expect(captionText == "Live Sandbox Benchmarks (1,800 RPS) and Monthly Layer 2 Spend")
        #expect(docOverflow <= 1.0, "Document overflowed horizontally by \(docOverflow)px")

        try await saveSnapshot(webView, named: "wide-image-and-table.png")

        // 4. Clicking the image opens the lightbox and closeLightbox() dismisses it
        let opened = (try await webView.evaluateJavaScript("""
            (() => {
                document.querySelector('#folio-root img').click();
                return !!document.getElementById('folio-lightbox');
            })()
        """) as? Bool) ?? false
        #expect(opened, "Clicking standalone image should open #folio-lightbox")
        let closed = (try await webView.evaluateJavaScript("""
            (() => {
                window.Folio.closeLightbox();
                return !document.getElementById('folio-lightbox');
            })()
        """) as? Bool) ?? false
        #expect(closed, "closeLightbox() should dismiss #folio-lightbox")
    }

    @Test("Generate README showcase screenshots when FOLIO_README_SHOTS_DIR is set")
    func readmeShowcaseCapture() async throws {
        guard let outPath = ProcessInfo.processInfo.environment["FOLIO_README_SHOTS_DIR"],
              !outPath.isEmpty else { return }
        let outDir = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        _ = NSApplication.shared

        // Save and restore UserDefaults keys touched during showcase capture.
        let keysToRestore: [String] = [
            FolioDefaults.theme.key,
            FolioDefaults.readingFont.key,
            FolioDefaults.bodyFontSize.key,
            FolioDefaults.readableWidth.key,
            FolioDefaults.fullWidth.key,
            FolioDefaults.recentVaults.key,
            FolioDefaults.expandedByVault.key,
            FolioDefaults.showSidebar.key,
            FolioDefaults.sidebarMode.key,
            FolioDefaults.sidebarWidth.key,
        ]
        let savedDefaults: [String: Any] = Dictionary(uniqueKeysWithValues: keysToRestore.compactMap { k in
            UserDefaults.standard.object(forKey: k).map { (k, $0) }
        })
        defer {
            for k in keysToRestore {
                if let v = savedDefaults[k] { UserDefaults.standard.set(v, forKey: k) }
                else { UserDefaults.standard.removeObject(forKey: k) }
            }
        }

        // Build a clean, realistic public git repo for the showcase screenshots.
        let tempParent = FileManager.default.temporaryDirectory.appendingPathComponent("folio-readme-\(UUID().uuidString)")
        let repoRoot = tempParent.appendingPathComponent("beacon-cloud")
        defer { try? FileManager.default.removeItem(at: tempParent) }
        try FileManager.default.createDirectory(at: repoRoot, withIntermediateDirectories: true)

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.currentDirectoryURL = repoRoot
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "Alex Rivera"
            env["GIT_AUTHOR_EMAIL"] = "alex@beacon.example"
            env["GIT_COMMITTER_NAME"] = "Alex Rivera"
            env["GIT_COMMITTER_EMAIL"] = "alex@beacon.example"
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
        }

        let rfcCommitted = """
        ---
        status: draft
        visibility: internal
        last_updated: 2026-12-16
        linear: ENG-142
        tags: [networking, architecture, rfc]
        related:
          - docs/architecture/request-flow.md
          - docs/runbooks/deploy-checklist.md
          - README.md
        ---

        # Edge Router Migration Proposal

        > Draft proposal for replacing the legacy multi-tier ingress mesh with a regional Go front door and Envoy Gateway.

        ## Summary

        All API traffic, webhooks, and live WebSocket sessions currently route through a shared ingress tier managed by `scripts/deploy/rollout.sh:42`. Moving to **isolated regional cells** cuts p99 routing overhead by 38% and removes custom native proxy plugins from the release path.

        ## Target Request Flow

        ```mermaid
        flowchart LR
            Client([Client]) --> Edge[Edge Shield]
            Edge --> Door[Regional Front Door]
            Door --> API[API Gateway]
            Door --> WS[Realtime Router]
            WS --> Worker[Session Worker]
        ```

        ## Options Compared

        | Option | Cold Start | Upgrade Path | Operational Overhead |
        | --- | --- | --- | --- |
        | **Envoy Gateway** | Fast (~1.2s) | Standard Helm chart | Low, zero custom C/Go ABI |
        | **Go on Fargate** | Sub-second | Rolling task deploy | Very low, native metrics |
        | **Legacy Mesh** | Slow (~14s) | Coupled `.so` rebuilds | High across 6 clusters |

        ## Rollout Plan

        1. **Shadow traffic in staging.** Mirror 5% of read-only API traffic for 48 hours and compare status codes and tail latency.
        2. **Cut over webhooks first.** Shift asynchronous delivery before live WebSocket streams so retries absorb any edge hiccup.
        3. **Decommission legacy ingress.** Remove custom proxy StatefulSets once all regional cells run clean for two release cycles.
        """

        let rfcModified = """
        ---
        status: draft
        visibility: internal
        last_updated: 2026-12-16
        linear: ENG-142
        tags: [networking, architecture, rfc]
        related:
          - docs/architecture/request-flow.md
          - docs/runbooks/deploy-checklist.md
          - README.md
        ---

        # Edge Router Migration Proposal

        > Draft proposal for replacing the legacy multi-tier ingress mesh with a regional Go front door and Envoy Gateway.

        ## Summary

        All API traffic, webhooks, and live WebSocket sessions currently route through a shared ingress tier managed by `scripts/deploy/rollout.sh:42`. Moving to **isolated regional cells** cuts p99 routing overhead by 42% and eliminates custom native proxy plugins from every weekly release.

        ## Target Request Flow

        ```mermaid
        flowchart LR
            Client([Client]) --> Edge[Edge Shield]
            Edge --> Door[Regional Front Door]
            Door --> API[API Gateway]
            Door --> WS[Realtime Router]
            WS --> Worker[Session Worker]
        ```

        ## Options Compared

        | Option | Cold Start | Upgrade Path | Operational Overhead |
        | --- | --- | --- | --- |
        | **Envoy Gateway** | Fast (~1.2s) | Standard Helm chart | Low, zero custom C/Go ABI |
        | **Go on Fargate** | Sub-second | Rolling task deploy | Very low, native metrics |
        | **Legacy Mesh** | Slow (~14s) | Coupled `.so` rebuilds | High across 6 clusters |

        ## Rollout Plan

        1. **Shadow traffic in staging.** Mirror 10% of read-only API traffic for 72 hours and verify status codes, header parity, and tail latency.
        2. **Cut over webhooks first.** Shift asynchronous delivery before live WebSocket streams so retries absorb any edge hiccup.
        3. **Decommission legacy ingress.** Remove custom proxy StatefulSets once all regional cells run clean for two release cycles.
        """

        let initialFiles: [String: String] = [
            "README.md": "# Beacon Cloud\n\nArchitecture docs, proposals, and runbooks.\n\nSee [Edge Router Migration](docs/proposals/2026-12-14-edge-router-migration.md).\n",
            "docs/architecture/request-flow.md": "---\nstatus: active\ntags: [architecture, networking]\n---\n# Request Flow\n\nEnd-to-end ingress topology. Referenced by [Edge Router Migration](../proposals/2026-12-14-edge-router-migration.md).\n",
            "docs/proposals/2026-12-14-edge-router-migration.md": rfcCommitted,
            "docs/runbooks/deploy-checklist.md": "---\nstatus: active\ntags: [runbook, deploy]\n---\n# Deploy Checklist\n\n1. Verify staging shadow metrics.\n2. Run canary rollout.\n",
            "scripts/deploy/rollout.sh": "#!/usr/bin/env bash\nset -euo pipefail\n# Regional rollout helper\necho \"Rolling out cell\"\n",
        ]

        for (rel, content) in initialFiles {
            let u = repoRoot.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: u, atomically: true, encoding: .utf8)
        }

        try git(["init", "-q"])
        try git(["add", "."])
        try git(["commit", "-q", "-m", "Initial docs"])

        // Create realistic working-tree changes so git badges and inline diff are live.
        try rfcModified.write(
            to: repoRoot.appendingPathComponent("docs/proposals/2026-12-14-edge-router-migration.md"),
            atomically: true, encoding: .utf8
        )
        try "# Deploy Checklist\n\n1. Verify staging shadow metrics.\n2. Run canary rollout.\n3. Confirm p99 latency under 12ms.\n".write(
            to: repoRoot.appendingPathComponent("docs/runbooks/deploy-checklist.md"),
            atomically: true, encoding: .utf8
        )
        let notesURL = repoRoot.appendingPathComponent("docs/notes/rollout-log.md")
        try FileManager.default.createDirectory(at: notesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# Rollout Log\n\nStaging shadow run started.\n".write(to: notesURL, atomically: true, encoding: .utf8)

        let canonicalRoot = repoRoot.standardizedFileURL.resolvingSymlinksInPath()
        let expandedPaths = [
            canonicalRoot.appendingPathComponent("docs").path,
            canonicalRoot.appendingPathComponent("docs/proposals").path,
            canonicalRoot.appendingPathComponent("docs/runbooks").path,
        ]
        UserDefaults.standard.set([canonicalRoot.path: expandedPaths], forKey: FolioDefaults.expandedByVault.key)
        UserDefaults.standard.set(true, forKey: FolioDefaults.showSidebar.key)
        UserDefaults.standard.set("tree", forKey: FolioDefaults.sidebarMode.key)
        UserDefaults.standard.set(280.0, forKey: FolioDefaults.sidebarWidth.key)

        let store = VaultStore(vault: canonicalRoot)
        store.start()
        // Wait for async git status snapshot to land.
        for _ in 0..<40 {
            if !store.git.fileStatuses.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let readmeURL = try #require(store.files.first { $0.relativePath == "README.md" }?.id)
        let runbookURL = try #require(store.files.first { $0.relativePath == "docs/runbooks/deploy-checklist.md" }?.id)
        let rfcURL = try #require(store.files.first { $0.relativePath == "docs/proposals/2026-12-14-edge-router-migration.md" }?.id)
        store.select(readmeURL, inNewTab: true)
        store.select(runbookURL, inNewTab: true)
        store.select(rfcURL, inNewTab: true)

        func findWebView(in view: NSView) -> WKWebView? {
            if let wv = view as? WKWebView { return wv }
            for sub in view.subviews {
                if let found = findWebView(in: sub) { return found }
            }
            return nil
        }

        func captureShowcase(
            theme: AppTheme,
            appearance: NSAppearance.Name,
            scheme: ColorScheme,
            showDiff: Bool,
            filename: String
        ) async throws {
            let settings = AppSettings()
            settings.theme = theme
            settings.readingFont = .system
            settings.bodyFontSize = 15.5
            settings.readableWidth = 680
            settings.fullWidth = false

            let ui = UIState()
            ui.showDiff = showDiff

            let winSize = NSSize(width: 1180, height: showDiff ? 825 : 865)
            let root = ContentView()
                .frame(width: winSize.width, height: winSize.height)
                .environmentObject(store)
                .environmentObject(settings)
                .environmentObject(ui)
                .preferredColorScheme(scheme)

            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: winSize)
            hosting.appearance = NSAppearance(named: appearance)

            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: winSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = settings.nsWindowBackground
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.orderOut(nil) }

            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(350))

            let webView = try #require(findWebView(in: hosting), "Expected mounted WKWebView in ContentView")

            // Wait for HTML + Mermaid SVG (and diff hunks when showDiff is enabled).
            for _ in 0..<60 {
                let ready = (try? await webView.evaluateJavaScript("""
                    (() => {
                        const root = document.getElementById('folio-root');
                        if (!root || root.innerText.trim().length < 80) return false;
                        const svgs = document.querySelectorAll('.mermaid svg').length;
                        if (svgs === 0) return false;
                        if (\(showDiff ? "true" : "false")) {
                            return document.querySelectorAll('.diff-word-ins, .folio-diff-added').length > 0;
                        }
                        return true;
                    })()
                """)) as? Bool ?? false
                if ready { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            // Extra settle tick for fonts & layout.
            try await Task.sleep(for: .milliseconds(250))
            hosting.layoutSubtreeIfNeeded()

            // Snapshot SwiftUI chrome at 2x.
            let chromeRep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: chromeRep)
            let chromeCG = try #require(chromeRep.cgImage)

            // Snapshot live WKWebView at 2x.
            let snapConfig = WKSnapshotConfiguration()
            snapConfig.rect = webView.bounds
            snapConfig.snapshotWidth = NSNumber(value: Double(webView.bounds.width))
            let webImage = try await webView.takeSnapshot(configuration: snapConfig)
            var webRectZero = NSRect(origin: .zero, size: webImage.size)
            let webCG = try #require(webImage.cgImage(forProposedRect: &webRectZero, context: nil, hints: nil))

            let webFrameInHost = webView.convert(webView.bounds, to: hosting)

            // Composite into a crisp studio macOS window frame with rounded corners, shadow, and traffic lights.
            let scale: CGFloat = 2
            let padX: CGFloat = 26
            let padTop: CGFloat = 20
            let padBottom: CGFloat = 34
            let canvasW = winSize.width + padX * 2
            let canvasH = winSize.height + padTop + padBottom
            let pxW = Int(canvasW * scale)
            let pxH = Int(canvasH * scale)

            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try #require(CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.scaleBy(x: scale, y: scale)

            // CoreGraphics coordinates have origin at bottom-left.
            let winRect = CGRect(x: padX, y: padBottom, width: winSize.width, height: winSize.height)
            let radius: CGFloat = 13
            let winPath = CGPath(roundedRect: winRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            // Drop shadow
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -10),
                blur: 24,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: theme == .dark ? 0.45 : 0.20)
            )
            ctx.setFillColor((settings.nsWindowBackground ?? .windowBackgroundColor).cgColor)
            ctx.addPath(winPath)
            ctx.fillPath()
            ctx.restoreGState()

            // Clipped window interior
            ctx.saveGState()
            ctx.addPath(winPath)
            ctx.clip()

            ctx.draw(chromeCG, in: winRect)

            // Place live WKWebView inside its exact frame (converting flipped AppKit Y
            // to bottom-left CoreGraphics Y), preserving the right 42pt for OutlineFloater.
            let webYInCG = hosting.isFlipped
                ? (winRect.maxY - webFrameInHost.maxY)
                : (winRect.minY + webFrameInHost.minY)
            let webDrawRect = CGRect(
                x: winRect.minX + webFrameInHost.minX,
                y: webYInCG,
                width: webFrameInHost.width,
                height: webFrameInHost.height
            )
            ctx.saveGState()
            let clipWebRect = CGRect(
                x: webDrawRect.minX,
                y: webDrawRect.minY,
                width: max(0, webDrawRect.width - 42),
                height: webDrawRect.height
            )
            ctx.clip(to: clipWebRect)
            ctx.draw(webCG, in: webDrawRect)
            ctx.restoreGState()

            // Draw native macOS traffic-light dots at top-left of the titlebar.
            let tlY = winRect.maxY - 19
            let dots: [(CGFloat, CGColor, CGColor)] = [
                (winRect.minX + 18, CGColor(red: 1.0, green: 0.373, blue: 0.341, alpha: 1), CGColor(red: 0.87, green: 0.26, blue: 0.23, alpha: 0.7)),
                (winRect.minX + 38, CGColor(red: 0.996, green: 0.737, blue: 0.180, alpha: 1), CGColor(red: 0.85, green: 0.60, blue: 0.10, alpha: 0.7)),
                (winRect.minX + 58, CGColor(red: 0.157, green: 0.784, blue: 0.251, alpha: 1), CGColor(red: 0.10, green: 0.64, blue: 0.18, alpha: 0.7)),
            ]
            for (cx, fill, stroke) in dots {
                let r = CGRect(x: cx - 6, y: tlY - 6, width: 12, height: 12)
                ctx.setFillColor(fill)
                ctx.fillEllipse(in: r)
                ctx.setStrokeColor(stroke)
                ctx.setLineWidth(0.5)
                ctx.strokeEllipse(in: r.insetBy(dx: 0.25, dy: 0.25))
            }
            ctx.restoreGState()

            // Subtle window hairline border
            ctx.addPath(winPath)
            ctx.setStrokeColor(
                theme == .dark
                    ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.14)
                    : CGColor(red: 0, green: 0, blue: 0, alpha: 0.12)
            )
            ctx.setLineWidth(0.75)
            ctx.strokePath()

            let finalCG = try #require(ctx.makeImage())
            let rep = NSBitmapImageRep(cgImage: finalCG)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outDir.appendingPathComponent(filename))
        }

        try await captureShowcase(theme: .paper, appearance: .aqua, scheme: .light, showDiff: false, filename: "reader-light.png")
        try await captureShowcase(theme: .dark, appearance: .darkAqua, scheme: .dark, showDiff: false, filename: "reader-dark.png")
        try await captureShowcase(theme: .paper, appearance: .aqua, scheme: .light, showDiff: true, filename: "diff-light.png")
        try await captureShowcase(theme: .dark, appearance: .darkAqua, scheme: .dark, showDiff: true, filename: "diff-dark.png")
    }
}
