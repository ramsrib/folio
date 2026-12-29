import SwiftUI
import AppKit
import WebKit

/// Payload delivered when the user invokes Copy Quote with Reference (⇧⌘C).
struct QuoteReference: Equatable, Sendable {
    let text: String
    let lineStart: Int?
    let lineEnd: Int?
    let heading: String?

    func formatted(relativePath: String) -> String {
        var meta: [String] = []
        if let heading, !heading.isEmpty { meta.append("§ \(heading)") }
        if let start = lineStart {
            if let end = lineEnd, end > start { meta.append("L\(start)–\(end)") }
            else { meta.append("L\(start)") }
        }
        let header = meta.isEmpty
            ? "`\(relativePath)`"
            : "`\(relativePath)` (\(meta.joined(separator: ", ")))"
        guard !text.isEmpty else { return header }
        let quoted = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> \($0)" }
            .joined(separator: "\n")
        return "\(header):\n\(quoted)"
    }
}

/// Persistent local `WKWebView` canvas for rendered Markdown documents.
/// Loaded once with the base Folio shell (`folio.css`, `mermaid.min.js`, `folio.js`);
/// document switches and live FSEvents reloads swap only `#folio-root` DOM for
/// sub-10ms, flash-free updates.
struct WebNoteView: NSViewRepresentable {
    let noteURL: URL?
    let renderedHTML: String
    let hasMermaid: Bool
    let renderKey: String
    let theme: AppTheme
    let readingFont: ReadingFont
    let bodyFontSize: Double
    let columnWidth: Double
    let loadRemoteImages: Bool
    let allowedRoots: [URL]
    let paletteShown: Bool
    let scrollRequest: Int?
    let copyReferencePulse: Int
    let closeLightboxPulse: Int
    @ObservedObject var find: FindModel

    var onOpenLink: (URL) -> Bool
    var onOpenCodeRef: (URL, Int?) -> Void
    var onCopyQuoteRef: (QuoteReference) -> Void
    var onLightboxChange: (Bool) -> Void = { _ in }
    var onReload: () -> Void = {}
    var onConsumedScrollRequest: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> FolioWebView {
        let coord = context.coordinator
        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.setURLSchemeHandler(FolioAssetSchemeHandler(), forURLScheme: "folio-asset")
        config.setURLSchemeHandler(coord.localFileHandler, forURLScheme: "folio-file")

        let controller = config.userContentController
        let proxy = WeakScriptHandler(target: coord)
        for name in ["folioCopy", "folioFindResult", "folioQuoteRef", "folioScroll", "folioLightbox"] {
            controller.add(proxy, name: name)
        }

        let webView = FolioWebView(frame: .zero, configuration: config)
        webView.writingToolsCoordinator = nil
        webView.navigationDelegate = coord
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.onCanScroll = { [weak coord] in
            guard let coord else { return false }
            return !coord.parent.paletteShown
        }
        coord.webView = webView
        coord.loadBaseShell(loadRemoteImages: loadRemoteImages)
        return webView
    }

    func updateNSView(_ webView: FolioWebView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        coord.localFileHandler.allowedRoots = allowedRoots
        coord.syncIfNeeded()
    }

    static func dismantleNSView(_ webView: FolioWebView, coordinator: Coordinator) {
        coordinator.parent.onLightboxChange(false)
        for name in ["folioCopy", "folioFindResult", "folioQuoteRef", "folioScroll", "folioLightbox"] {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
        webView.navigationDelegate = nil
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: WebNoteView
        weak var webView: FolioWebView?
        let localFileHandler = FolioLocalFileSchemeHandler()

        private var shellLoaded = false
        private var shellAllowsRemoteImages: Bool?
        private var lastRenderKey = ""
        private var lastNoteURL: URL?
        private var lastThemeKey = ""
        private var lastFindKey = ""
        private var lastFindCurrent = -1
        private var lastCopyPulse = 0
        private var lastCloseLightboxPulse = 0
        private var scrollOffsets: [URL: Double] = [:]

        init(parent: WebNoteView) {
            self.parent = parent
            self.lastCopyPulse = parent.copyReferencePulse
            self.lastCloseLightboxPulse = parent.closeLightboxPulse
        }

        func loadBaseShell(loadRemoteImages: Bool) {
            guard let webView else { return }
            shellLoaded = false
            shellAllowsRemoteImages = loadRemoteImages
            parent.onLightboxChange(false)
            let imgSrc = loadRemoteImages
                ? "folio-file: data: https: http:"
                : "folio-file: data:"
            let csp = "default-src 'none'; style-src folio-asset: 'unsafe-inline'; script-src folio-asset:; img-src \(imgSrc); font-src folio-asset: data:; form-action 'none'; base-uri 'none';"
            let shell = """
            <!doctype html>
            <html data-theme="\(parent.theme.rawValue)">
            <head>
            <meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <link rel="stylesheet" href="folio-asset://web/folio.css">
            </head>
            <body writingsuggestions="false" spellcheck="false">
            <div id="folio-shell"><article id="folio-root" writingsuggestions="false" spellcheck="false"></article></div>
            <script src="folio-asset://web/folio.js"></script>
            </body>
            </html>
            """
            webView.loadHTMLString(shell, baseURL: URL(string: "folio-asset://web/"))
        }

        func syncIfNeeded() {
            // If remote-image CSP policy flipped, reload the shell once so the new CSP takes effect.
            if shellAllowsRemoteImages != parent.loadRemoteImages {
                lastRenderKey = ""
                lastThemeKey = ""
                loadBaseShell(loadRemoteImages: parent.loadRemoteImages)
                return
            }
            guard shellLoaded else { return }

            // 1. Theme / typography vars
            let themeKey = "\(parent.theme.rawValue)|\(parent.readingFont.rawValue)|\(parent.bodyFontSize)|\(parent.columnWidth)"
            if themeKey != lastThemeKey {
                lastThemeKey = themeKey
                pushTheme()
            }

            // 2. Document HTML swap
            if parent.renderKey != lastRenderKey {
                let sameNote = parent.noteURL != nil && parent.noteURL == lastNoteURL
                lastRenderKey = parent.renderKey
                lastNoteURL = parent.noteURL
                lastFindKey = ""   // re-run find on updated DOM if find bar is active
                pushDocument(preserveScroll: sameNote)
            }

            // 3. Heading scroll request
            if let anchor = parent.scrollRequest {
                callJS("window.Folio.scrollToAnchor(\(anchor));")
                let consume = parent.onConsumedScrollRequest
                DispatchQueue.main.async { consume() }
            }

            // 4. Find in page
            syncFind()

            // 5. Copy Quote with Reference (⇧⌘C)
            if parent.copyReferencePulse != lastCopyPulse {
                lastCopyPulse = parent.copyReferencePulse
                callJS("window.Folio.extractQuoteReference();")
            }

            // 6. Dismiss image lightbox on Esc
            if parent.closeLightboxPulse != lastCloseLightboxPulse {
                lastCloseLightboxPulse = parent.closeLightboxPulse
                callJS("window.Folio.closeLightbox();")
            }
        }

        private func pushTheme() {
            let family: String
            switch parent.readingFont {
            case .system: family = #"-apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif"#
            case .serif:  family = #"ui-serif, "New York", Georgia, serif"#
            case .mono:   family = #"ui-monospace, "SF Mono", Menlo, monospace"#
            }
            let widthVal: Any = parent.columnWidth.isFinite ? Int(parent.columnWidth) : "full"
            let cfg: [String: Any] = [
                "theme": parent.theme.rawValue,
                "fontFamily": family,
                "fontSize": parent.bodyFontSize,
                "columnWidth": widthVal,
            ]
            if let json = Self.toJSON(cfg) {
                callJS("window.Folio.setTheme(\(json));")
            }
        }

        private func pushDocument(preserveScroll: Bool) {
            var payload: [String: Any] = [
                "html": parent.renderedHTML,
                "hasMermaid": parent.hasMermaid,
                "preserveScroll": preserveScroll,
            ]
            if !preserveScroll, let url = parent.noteURL, let savedY = scrollOffsets[url] {
                payload["restoreScrollY"] = savedY
            }
            if let json = Self.toJSON(payload) {
                callJS("window.Folio.setDocument(\(json));")
            }
        }

        private func syncFind() {
            let find = parent.find
            if !find.active || find.query.isEmpty {
                if !lastFindKey.isEmpty {
                    lastFindKey = ""
                    lastFindCurrent = -1
                    callJS("window.Folio.clearFind();")
                    if find.total != 0 { find.total = 0 }
                    if find.current != 0 { find.current = 0 }
                }
                return
            }
            let key = "\(find.query)|\(find.caseSensitive)"
            if key != lastFindKey {
                lastFindKey = key
                lastFindCurrent = find.current
                if let q = Self.toJSON(find.query) {
                    callJS("window.Folio.find(\(q), \(find.caseSensitive ? "true" : "false"), \(find.current));")
                }
            } else if find.current != lastFindCurrent {
                lastFindCurrent = find.current
                callJS("window.Folio.focusFind(\(find.current));")
            }
        }

        private func callJS(_ js: String) {
            webView?.evaluateJavaScript(js, completionHandler: nil)
        }

        private static func toJSON(_ value: Any) -> String? {
            guard JSONSerialization.isValidJSONObject(value) else {
                if let s = value as? String,
                   let data = try? JSONSerialization.data(withJSONObject: [s]),
                   let arr = String(data: data, encoding: .utf8),
                   arr.count >= 2 {
                    return String(arr.dropFirst().dropLast())
                }
                return nil
            }
            guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            shellLoaded = true
            // Reset render/theme keys so a shell reload always re-applies theme,
            // document DOM, and saved scroll offset.
            lastRenderKey = ""
            lastThemeKey = ""
            lastFindKey = ""
            lastNoteURL = nil
            syncIfNeeded()
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            // Handle WebKit's right-click "Reload" by refreshing the vault + base shell
            if navigationAction.navigationType == .reload {
                decisionHandler(.cancel)
                parent.onReload()
                loadBaseShell(loadRemoteImages: parent.loadRemoteImages)
                return
            }
            // Allow the initial base-shell load
            if navigationAction.navigationType == .other,
               navigationAction.request.url?.scheme == "folio-asset" {
                decisionHandler(.allow)
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            // Same-page fragment link (e.g. footnote `#fn-1` or heading `#setup`)
            if url.scheme == "folio-asset", url.host == "web",
               let frag = url.fragment, !frag.isEmpty,
               (url.path.isEmpty || url.path == "/") {
                if let q = Self.toJSON(frag) {
                    callJS("window.Folio.scrollToSlug(\(q));")
                }
                decisionHandler(.cancel)
                return
            }

            // Clickable repo code reference (`folio://code-ref?path=...&line=...`).
            // Require a real user click and canonicalize symlinks against allowedRoots so
            // arbitrary Markdown links cannot escape the open repository.
            if navigationAction.navigationType == .linkActivated,
               url.scheme == "folio", url.host == "code-ref",
               let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let path = comps.queryItems?.first(where: { $0.name == "path" })?.value {
                let candidate = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                let inRoot = parent.allowedRoots.contains { root in
                    let canon = root.resolvingSymlinksInPath().path
                    let prefix = canon.hasSuffix("/") ? canon : canon + "/"
                    return candidate.path.hasPrefix(prefix)
                }
                if inRoot, FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                    let line = comps.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init)
                    parent.onOpenCodeRef(candidate, line)
                }
                decisionHandler(.cancel)
                return
            }

            // Relative local links resolved against our `folio-asset://web/` baseURL
            if url.scheme == "folio-asset", url.host == "web" {
                var rel = url.path
                if rel.hasPrefix("/") { rel.removeFirst() }
                if let frag = url.fragment, !frag.isEmpty { rel += "#\(frag)" }
                if let localURL = URL(string: rel) {
                    _ = parent.onOpenLink(localURL)
                }
                decisionHandler(.cancel)
                return
            }

            _ = parent.onOpenLink(url)
            decisionHandler(.cancel)
        }

        // MARK: WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let dict = message.body as? [String: Any] else { return }
            switch message.name {
            case "folioCopy":
                if let text = dict["text"] as? String {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            case "folioFindResult":
                let total = dict["total"] as? Int ?? 0
                let current = dict["current"] as? Int ?? 0
                lastFindCurrent = current
                if parent.find.total != total { parent.find.total = total }
                if parent.find.current != current { parent.find.current = current }
            case "folioQuoteRef":
                let ref = QuoteReference(
                    text: dict["text"] as? String ?? "",
                    lineStart: dict["lineStart"] as? Int,
                    lineEnd: dict["lineEnd"] as? Int,
                    heading: dict["heading"] as? String
                )
                parent.onCopyQuoteRef(ref)
            case "folioScroll":
                if let url = parent.noteURL, let y = dict["y"] as? Double {
                    scrollOffsets[url] = y
                }
            case "folioLightbox":
                let open = dict["open"] as? Bool ?? false
                parent.onLightboxChange(open)
            default:
                break
            }
        }
    }
}

/// Breaks the retain cycle between `WKUserContentController` and Coordinator.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// `WKWebView` subclass restoring Folio's native vim scrolling (`j`/`k`/`h`/`l`,
/// `d`/`u`/`⌃D`/`⌃U`, `space`/`⇧space`/`⌃F`/`⌃B`, `gg`, `G`) without letting
/// unmodified keys beep or fight text selection.
final class FolioWebView: WKWebView {
    var onCanScroll: (() -> Bool)?
    private var pendingG: Date?

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSResponder.showWritingTools(_:)) { return false }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        guard onCanScroll?() ?? true else { super.keyDown(with: event); return }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Never hijack ⌘ or ⌥ shortcuts (menus, copy, find, tabs).
        if mods.contains(.command) || mods.contains(.option) {
            super.keyDown(with: event)
            return
        }

        let chars = event.charactersIgnoringModifiers ?? ""
        let pageHeight = max(200, bounds.height - 60)

        if mods == .control {
            switch chars.lowercased() {
            case "d": evaluateJavaScript("window.Folio?.scrollBy(0, \(Int(pageHeight * 0.5)));"); return
            case "u": evaluateJavaScript("window.Folio?.scrollBy(0, \(-Int(pageHeight * 0.5)));"); return
            case "f": evaluateJavaScript("window.Folio?.scrollBy(0, \(Int(pageHeight * 0.9)));"); return
            case "b": evaluateJavaScript("window.Folio?.scrollBy(0, \(-Int(pageHeight * 0.9)));"); return
            default: break
            }
        }

        if mods.isEmpty || mods == .shift {
            switch (chars, mods) {
            case ("j", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, 64);"); return
            case ("k", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, -64);"); return
            case ("h", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(-64, 0);"); return
            case ("l", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(64, 0);"); return
            case ("d", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, \(Int(pageHeight * 0.5)));"); return
            case ("u", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, \(-Int(pageHeight * 0.5)));"); return
            case (" ", []):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, \(Int(pageHeight * 0.9)));"); return
            case (" ", .shift):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollBy(0, \(-Int(pageHeight * 0.9)));"); return
            case ("G", .shift):
                pendingG = nil; evaluateJavaScript("window.Folio?.scrollToEdge(false);"); return
            case ("g", []):
                let now = Date()
                if let prev = pendingG, now.timeIntervalSince(prev) < 0.6 {
                    pendingG = nil
                    evaluateJavaScript("window.Folio?.scrollToEdge(true);")
                } else {
                    pendingG = now
                }
                return
            default:
                pendingG = nil
            }
        }

        super.keyDown(with: event)
    }
}

/// Sandboxed `WKWebView` for rendering standalone local `.html` / `.htm` artifacts
/// inside a repository (decks, dashboards, diagrams). External links open in the
/// user's browser; local sibling assets within the repo stay readable.
struct LocalHTMLArtifactView: NSViewRepresentable {
    let fileURL: URL
    let readAccessRoot: URL
    let revision: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.writingToolsBehavior = .none
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.writingToolsCoordinator = nil
        webView.navigationDelegate = context.coordinator
        context.coordinator.load(fileURL, accessRoot: readAccessRoot, revision: revision, in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.load(fileURL, accessRoot: readAccessRoot, revision: revision, in: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var loadedURL: URL?
        private var loadedRevision: Int = -1
        private var allowedRootPath: String?

        func load(_ url: URL, accessRoot: URL, revision: Int, in webView: WKWebView) {
            guard url != loadedURL || revision != loadedRevision else { return }
            loadedURL = url
            loadedRevision = revision
            allowedRootPath = accessRoot.resolvingSymlinksInPath().path
            Self.loadLocalHTML(url, accessRoot: accessRoot, into: webView)
        }

        private static func isInsideRoot(_ fileURL: URL, root: URL) -> Bool {
            let resolvedFile = fileURL.resolvingSymlinksInPath().path
            let resolvedRoot = root.resolvingSymlinksInPath().path
            let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            return resolvedFile == resolvedRoot || resolvedFile.hasPrefix(prefix)
        }

        /// Loads a local `.html` file into `WKWebView` after verifying canonical path
        /// confinement inside `accessRoot`, and enforcing UTF-8 decoding when
        /// agent-authored HTML fragments omit `<meta charset="utf-8">`.
        static func loadLocalHTML(_ url: URL, accessRoot: URL, into webView: WKWebView) {
            let resolvedFile = url.resolvingSymlinksInPath()
            let resolvedRoot = accessRoot.resolvingSymlinksInPath()
            guard isInsideRoot(resolvedFile, root: resolvedRoot) else { return }
            if let data = try? Data(contentsOf: resolvedFile) {
                let prefix = String(data: data.prefix(2048), encoding: .utf8)?.lowercased() ?? ""
                if !prefix.contains("charset") {
                    webView.load(data, mimeType: "text/html", characterEncodingName: "utf-8", baseURL: resolvedFile)
                    return
                }
            }
            webView.loadFileURL(resolvedFile, allowingReadAccessTo: resolvedRoot)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if url.isFileURL {
                if let rootPath = allowedRootPath {
                    let allowed = Self.isInsideRoot(url, root: URL(fileURLWithPath: rootPath))
                    decisionHandler(allowed ? .allow : .cancel)
                } else {
                    decisionHandler(.cancel)
                }
                return
            }
            if navigationAction.navigationType == .linkActivated,
               (url.scheme == "https" || url.scheme == "http") {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.cancel)
        }
    }
}
