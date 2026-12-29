import SwiftUI
import AppKit
import os

/// macOS document reader: renders Markdown via `MarkdownHTMLRenderer` (`swift-markdown`
/// + `Yams`) inside a persistent local `WKWebView` canvas (`WebNoteView`), or opens
/// standalone `.html` artifacts in a sandboxed `LocalHTMLArtifactView`.
struct NoteReader: View {
    @ObservedObject var find: FindModel
    var diffOverlay: MarkdownHTMLRenderer.DiffOverlay? = nil
    var onOpenCodeRef: (URL, Int?) -> Void = { _, _ in }
    var onCopyQuoteRef: (QuoteReference) -> Void = { _ in }

    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings

    @State private var renderedHTML = ""
    @State private var hasMermaid = false
    @State private var renderKey = ""

    private var isHTMLArtifact: Bool {
        vault.selection.map(VaultStore.isHTML) ?? false
    }

    private var documentTitle: String? {
        vault.selection.map { ($0.lastPathComponent as NSString).deletingPathExtension }
    }

    private var backlinkItems: [MarkdownHTMLRenderer.BacklinkItem] {
        // Deduplicate multiple references from the same source doc into one crisp row.
        var seen: Set<URL> = []
        var out: [MarkdownHTMLRenderer.BacklinkItem] = []
        for link in vault.backlinks where seen.insert(link.source).inserted {
            out.append(.init(
                sourceName: link.sourceName,
                relativePath: vault.relativePath(for: link.source),
                context: link.context
            ))
        }
        return out
    }

    private var contentKey: String {
        let diffSig: String
        if let overlay = diffOverlay {
            var h = Hasher()
            for line in overlay.addedLines.sorted() { h.combine(line) }
            for key in overlay.deletedBeforeLine.keys.sorted() {
                h.combine(key)
                for chunk in overlay.deletedBeforeLine[key] ?? [] { h.combine(chunk) }
            }
            diffSig = "d:\(overlay.addedLines.count):\(overlay.deletedBeforeLine.count):\(h.finalize())"
        } else {
            diffSig = "d:0"
        }
        return "\(vault.selection?.path ?? "")|\(vault.content.count)|\(vault.content.hashValue)|\(settings.lineBreaks.rawValue)|\(settings.loadRemoteImages)|\(settings.showInlineTitle)|\(diffSig)|b:\(backlinkItems.count)|r:\(vault.revision):\(vault.assetRevision)"
    }

    private var allowedRoots: [URL] {
        var roots: [URL] = []
        if let root = vault.vaultURL { roots.append(root) }
        if let dir = vault.selection?.deletingLastPathComponent() { roots.append(dir) }
        return roots
    }

    var body: some View {
        Group {
            if isHTMLArtifact, let fileURL = vault.selection {
                LocalHTMLArtifactView(
                    fileURL: fileURL,
                    readAccessRoot: vault.vaultURL ?? fileURL.deletingLastPathComponent(),
                    revision: vault.revision
                )
            } else {
                WebNoteView(
                    noteURL: vault.selection,
                    renderedHTML: renderedHTML,
                    hasMermaid: hasMermaid,
                    renderKey: renderKey,
                    theme: settings.theme,
                    readingFont: settings.readingFont,
                    bodyFontSize: settings.bodyFontSize,
                    columnWidth: settings.columnWidth(for: vault.selection),
                    loadRemoteImages: settings.loadRemoteImages,
                    allowedRoots: allowedRoots,
                    paletteShown: ui.anyPaletteShown,
                    scrollRequest: vault.scrollRequest,
                    copyReferencePulse: ui.copyReferencePulse,
                    closeLightboxPulse: ui.closeLightboxPulse,
                    find: find,
                    onOpenLink: { DocumentLinkRouter.open($0, in: vault) },
                    onOpenCodeRef: onOpenCodeRef,
                    onCopyQuoteRef: onCopyQuoteRef,
                    onLightboxChange: { ui.showImageLightbox = $0 },
                    onReload: { vault.refresh() },
                    onConsumedScrollRequest: { [note = vault.selection, request = vault.scrollRequest] in
                        if vault.selection == note, vault.scrollRequest == request { vault.scrollRequest = nil }
                    }
                )
            }
        }
        .onDisappear { ui.showImageLightbox = false }
        .onChange(of: vault.selection) { ui.showImageLightbox = false }
        .task(id: contentKey) {
            guard !isHTMLArtifact else { return }
            let t0 = ContinuousClock.now
            let opts = MarkdownHTMLRenderer.Options(
                lineBreaks: settings.lineBreaks,
                loadRemoteImages: settings.loadRemoteImages,
                noteURL: vault.selection,
                repoRoot: vault.vaultURL,
                showInlineTitle: settings.showInlineTitle,
                documentTitle: documentTitle,
                diffOverlay: diffOverlay,
                backlinks: backlinkItems
            )
            let result = MarkdownHTMLRenderer.render(vault.content, options: opts)
            // Key WebNoteView updates by rendered HTML output rather than revision
            // counters so edits to unrelated notes/assets never reset scroll,
            // text selection, find highlights, or an open image lightbox.
            let nextKey = "\(vault.selection?.path ?? "")|\(result.html.count)|\(result.html.hashValue)"
            if nextKey != renderKey {
                renderedHTML = result.html
                hasMermaid = result.hasMermaid
                renderKey = nextKey
            }
            let us = (ContinuousClock.now - t0).components.attoseconds / 1_000_000_000_000
            Logger(subsystem: "com.sriramb.folio", category: "perf")
                .debug("html render: \(us)µs (\(result.headings.count) headings)")
        }
    }
}
