import Foundation
import Markdown

/// Spec-compliant CommonMark + GFM + YAML frontmatter to HTML renderer, built on
/// `apple/swift-markdown` (`cmark-gfm`) and `Yams`. Every rendered block carries
/// exact 1-based file line ranges (`data-line-start` / `data-line-end`) so quote
/// citation copy (`⇧⌘C`), outline jumping, and inline diffs stay exact.
enum MarkdownHTMLRenderer {
    struct HeadingInfo: Equatable, Sendable {
        let level: Int
        let title: String
        let slug: String
        let line: Int      // 1-based line in original file
        let anchor: Int    // UTF-16 char offset in original file
    }

    /// Optional diff metadata fed into the renderer for inline rendered diff mode.
    struct DiffOverlay: Sendable {
        /// 1-based file lines in the current document that were added or modified.
        let addedLines: Set<Int>
        /// Deleted chunks keyed by the 1-based current-file line they precede
        /// (0 = top of file, Int.max = end of file).
        let deletedBeforeLine: [Int: [String]]

        var isEmpty: Bool { addedLines.isEmpty && deletedBeforeLine.isEmpty }
    }

    struct BacklinkItem: Equatable, Sendable {
        let sourceName: String
        let relativePath: String
        let context: String
    }

    struct Options: Sendable {
        var lineBreaks: LineBreakMode = .auto
        var loadRemoteImages: Bool = true
        var noteURL: URL? = nil
        var repoRoot: URL? = nil
        var showInlineTitle: Bool = false
        var documentTitle: String? = nil
        var diffOverlay: DiffOverlay? = nil
        var backlinks: [BacklinkItem] = []
    }

    struct Result: Sendable {
        let html: String
        let frontmatter: Frontmatter.Parsed
        let headings: [HeadingInfo]
        let hasMermaid: Bool
    }

    // MARK: - Public API

    nonisolated static func render(_ markdown: String, options: Options = Options()) -> Result {
        let fm = Frontmatter.parse(markdown)
        let (bodyWithoutFootnotes, footnotes) = extractFootnotes(from: fm.body)
        let doc = Document(parsing: bodyWithoutFootnotes)
        let lineStarts = computeLineStartOffsets(in: fm.body, baseOffset: fm.bodyCharOffset)
        let sourceLines = splitCommonMarkLines(bodyWithoutFootnotes)

        var visitor = HTMLVisitor(
            options: options,
            bodyLineOffset: fm.bodyLineOffset,
            lineStarts: lineStarts,
            sourceLines: sourceLines,
            footnoteOrder: footnotes.order
        )
        var out = ""
        out.reserveCapacity(markdown.utf8.count * 2)

        if options.showInlineTitle, let title = options.documentTitle, !title.isEmpty {
            out += "<h1 class=\"folio-inline-title\">\(escapeHTML(title))</h1>\n"
        }

        if !fm.isEmpty || !options.backlinks.isEmpty {
            out += renderFrontmatter(fm, options: options)
        }

        out += visitor.renderDocument(doc)

        if !footnotes.definitions.isEmpty {
            out += renderFootnotesSection(footnotes, options: options)
        }

        if !options.backlinks.isEmpty {
            out += renderBacklinksSection(options.backlinks)
        }

        return Result(html: out, frontmatter: fm, headings: visitor.headings, hasMermaid: visitor.hasMermaid)
    }

    /// Fast heading extraction sharing the exact same slug + anchor rules as the renderer.
    nonisolated static func headings(in markdown: String) -> [HeadingInfo] {
        let fm = Frontmatter.parse(markdown)
        let doc = Document(parsing: fm.body)
        let lineStarts = computeLineStartOffsets(in: fm.body, baseOffset: fm.bodyCharOffset)
        var usedSlugs: Set<String> = []
        var out: [HeadingInfo] = []
        for child in doc.children {
            guard let h = child as? Markdown.Heading else { continue }
            let title = plainText(of: h).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let slug = uniqueSlug(for: title, used: &usedSlugs)
            let bodyLine = h.range?.lowerBound.line ?? 1
            let fileLine = bodyLine + fm.bodyLineOffset
            let anchor = lineStarts.indices.contains(bodyLine - 1) ? lineStarts[bodyLine - 1] : fm.bodyCharOffset
            out.append(HeadingInfo(level: h.level, title: title, slug: slug, line: fileLine, anchor: anchor))
        }
        return out
    }

    nonisolated static func headingSlug(for text: String) -> String {
        text.lowercased().reduce(into: "") { slug, ch in
            if ch.isWhitespace { slug.append("-") }
            else if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" { slug.append(ch) }
        }
    }

    nonisolated static func uniqueSlug(for title: String, used: inout Set<String>) -> String {
        let base = headingSlug(for: title)
        var slug = base.isEmpty ? "section" : base
        var suffix = 0
        while !used.insert(slug).inserted {
            suffix += 1
            slug = "\(base.isEmpty ? "section" : base)-\(suffix)"
        }
        return slug
    }

    // MARK: - Frontmatter HTML

    nonisolated private static func renderFrontmatter(_ fm: Frontmatter.Parsed, options: Options) -> String {
        let lineEndAttr = fm.bodyLineOffset > 0 ? " data-line-start=\"1\" data-line-end=\"\(fm.bodyLineOffset)\"" : ""
        var out = "<header class=\"folio-meta\"\(lineEndAttr)>\n"

        // Two-zone masthead header:
        // Left (.fm-facts): static, fixed-position document facts (status, visibility, type, date)
        // Right (.fm-actions): fixed-order disclosure controls (Related, Backlinks, Properties)
        // Dynamic external links (0..N, which grow arbitrarily) sit cleanly in their own strip below
        // so the primary row never staircases or shifts fixed items.
        var facts: [String] = []
        if let status = fm.status {
            let cls = statusBadgeClass(status)
            facts.append("<span class=\"fm-status \(cls)\"><span class=\"fm-dot\"></span>\(escapeHTML(status))</span>")
        }

        var metaParts: [String] = []
        if let vis = fm.visibility {
            let isInternal = vis.lowercased().contains("internal") || vis.lowercased().contains("private")
            let cls = isInternal ? "fm-fact fm-visibility-internal" : "fm-fact fm-visibility"
            let icon = isInternal
                ? "<svg class=\"fm-lock\" viewBox=\"0 0 12 12\" width=\"10\" height=\"10\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M3.5 5V3.75a2.5 2.5 0 0 1 5 0V5h.75c.41 0 .75.34.75.75v4.5c0 .41-.34.75-.75.75h-6.5A.75.75 0 0 1 2 10.25v-4.5c0-.41.34-.75.75-.75H3.5zm1.25 0h2.5V3.75a1.25 1.25 0 1 0-2.5 0V5z\"/></svg>"
                : ""
            metaParts.append("<span class=\"\(cls)\">\(icon)\(escapeHTML(vis))</span>")
        }
        if let docType = fm.docType {
            metaParts.append("<span class=\"fm-fact fm-type\">\(escapeHTML(docType))</span>")
        }
        if let updated = fm.lastUpdated {
            metaParts.append("<span class=\"fm-fact fm-date\">Updated \(escapeHTML(updated))</span>")
        } else if let started = fm.started {
            metaParts.append("<span class=\"fm-fact fm-date\">Started \(escapeHTML(started))</span>")
        }
        let externalLinks = fm.externalLinks
        // Keep at most 1 external link inline on the primary metadata row so the
        // bar stays single-line in the default 740px reading column even after
        // async Backlinks finish indexing; 2+ links sit on a quiet second row
        // from the first frame.
        if externalLinks.count == 1, let ext = externalLinks.first {
            metaParts.append("<a class=\"fm-ext-link fm-ext-inline\" href=\"\(escapeAttr(ext.url))\">\(escapeHTML(ext.label))<svg class=\"fm-ext-arrow\" viewBox=\"0 0 12 12\" width=\"9\" height=\"9\" aria-hidden=\"true\"><path fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M3.5 8.5 L8.5 3.5 M4.25 3.5 H8.5 V7.75\"/></svg></a>")
        }
        if !metaParts.isEmpty {
            facts.append("<span class=\"fm-fact-list\">\(metaParts.joined(separator: "<span class=\"fm-sep\" aria-hidden=\"true\">·</span>"))</span>")
        }

        let chevronSVG = "<svg class=\"fm-caret\" viewBox=\"0 0 12 12\" width=\"10\" height=\"10\" aria-hidden=\"true\"><path fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M3 4.5 L6 7.5 L9 4.5\"/></svg>"
        let downArrowSVG = "<svg class=\"fm-caret fm-down-arrow\" viewBox=\"0 0 12 12\" width=\"10\" height=\"10\" aria-hidden=\"true\"><path fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M6 2.5 V9.5 M3.5 7 L6 9.5 L8.5 7\"/></svg>"

        var toggles: [String] = []
        let related = fm.relatedPaths
        if !related.isEmpty {
            toggles.append("<button type=\"button\" class=\"fm-toggle\" data-toggle-panel=\"fm-panel-related\" aria-expanded=\"false\">Related <span class=\"fm-count\">\(related.count)</span>\(chevronSVG)</button>")
        }
        if !options.backlinks.isEmpty {
            let n = options.backlinks.count
            toggles.append("<a class=\"fm-toggle fm-backlinks-jump\" href=\"#folio-backlinks\">Backlinks <span class=\"fm-count\">\(n)</span>\(downArrowSVG)</a>")
        }
        if !fm.entries.isEmpty {
            toggles.append("<button type=\"button\" class=\"fm-toggle\" data-toggle-panel=\"fm-panel-props\" aria-expanded=\"false\">Properties <span class=\"fm-count\">\(fm.entries.count)</span>\(chevronSVG)</button>")
        }

        if !facts.isEmpty || !toggles.isEmpty {
            out += "<div class=\"fm-bar\">\n"
            if !facts.isEmpty {
                out += "<div class=\"fm-facts\">\(facts.joined(separator: "\n"))</div>\n"
            }
            if !toggles.isEmpty {
                out += "<div class=\"fm-actions\">\(toggles.joined(separator: "\n"))</div>\n"
            }
            out += "</div>\n"
        }

        if externalLinks.count >= 2 {
            let linksHTML = externalLinks.map { ext in
                "<a class=\"fm-ext-link fm-ext-inline\" href=\"\(escapeAttr(ext.url))\">\(escapeHTML(ext.label))<svg class=\"fm-ext-arrow\" viewBox=\"0 0 12 12\" width=\"9\" height=\"9\" aria-hidden=\"true\"><path fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M3.5 8.5 L8.5 3.5 M4.25 3.5 H8.5 V7.75\"/></svg></a>"
            }.joined(separator: "<span class=\"fm-sep\" aria-hidden=\"true\">·</span>")
            out += "<div class=\"fm-links-row\">\(linksHTML)</div>\n"
        }

        // Collapsible related documents row (collapsed by default, flat & unified with LINKS)
        if !related.isEmpty {
            out += "<details id=\"fm-panel-related\" class=\"fm-drawer fm-drawer-inline\"><summary hidden>Related</summary><div class=\"fm-related-row\"><span class=\"fm-links-label\">Related</span><div class=\"fm-related-list\">"
            for rel in related {
                let display = relatedDisplayName(rel)
                let href = localLinkURL(rel)
                out += "<a class=\"fm-ref-chip\" href=\"\(escapeAttr(href))\" title=\"\(escapeAttr(rel))\">\(escapeHTML(display))</a>"
            }
            out += "</div></div></details>\n"
        }

        // Collapsible full YAML properties drawer (collapsed by default, searchable via ⌘F)
        if !fm.entries.isEmpty {
            out += "<details id=\"fm-panel-props\" class=\"fm-drawer\"><summary hidden>Properties</summary><dl class=\"fm-grid\">"
            for entry in fm.entries {
                out += "<dt>\(escapeHTML(entry.key))</dt><dd>"
                switch entry.value {
                case .scalar(let s):
                    out += renderFrontmatterValue(s, key: entry.key)
                case .list(let listItems):
                    if entry.key.lowercased() == "tags" {
                        out += listItems.map { "<span class=\"folio-tag\">#\(escapeHTML($0))</span>" }.joined(separator: " ")
                    } else if entry.key.lowercased() == "related" {
                        out += listItems.map { rel in
                            let href = rel.contains("://") ? rel : localLinkURL(rel)
                            return "<a href=\"\(escapeAttr(href))\">\(escapeHTML(rel))</a>"
                        }.joined(separator: "<br>")
                    } else {
                        out += listItems.map { "<span class=\"fm-chip\">\(escapeHTML($0))</span>" }.joined(separator: " ")
                    }
                case .mapping(let pairs):
                    out += pairs.map { "<span class=\"fm-subkey\">\(escapeHTML($0.0)):</span> \(escapeHTML($0.1))" }
                        .joined(separator: "<br>")
                }
                out += "</dd>"
            }
            out += "</dl></details>\n"
        }

        out += "</header>\n"
        return out
    }

    nonisolated private static func renderBacklinksSection(_ backlinks: [BacklinkItem]) -> String {
        let count = backlinks.count
        var out = "<section id=\"folio-backlinks\" class=\"folio-backlinks\">\n"
        out += "<div class=\"backlinks-header\">Referenced by \(count) \(count == 1 ? "document" : "documents")</div>\n"
        out += "<div class=\"backlinks-list\">\n"
        for item in backlinks {
            let href = localLinkURL(item.relativePath)
            out += """
            <a class="backlink-row" href="\(escapeAttr(href))">
              <div class="backlink-title">\(escapeHTML(item.sourceName)) <span class="backlink-path">\(escapeHTML(item.relativePath))</span></div>
              <div class="backlink-context">\(escapeHTML(item.context))</div>
            </a>
            """
        }
        out += "</div>\n</section>\n"
        return out
    }

    nonisolated private static func renderFrontmatterValue(_ value: String, key: String) -> String {
        if value.hasPrefix("https://") || value.hasPrefix("http://") {
            return "<a href=\"\(escapeAttr(value))\">\(escapeHTML(value))</a>"
        }
        if key.lowercased() == "related" {
            return "<a href=\"\(escapeAttr(localLinkURL(value)))\">\(escapeHTML(value))</a>"
        }
        return renderInlineTextExtensions(value)
    }

    nonisolated private static func statusBadgeClass(_ status: String) -> String {
        switch status.lowercased() {
        case "approved", "done", "complete", "completed", "published", "active", "shipped":
            return "fm-status-green"
        case "in-progress", "in_progress", "in progress", "review", "in-review", "proposed":
            return "fm-status-blue"
        case "draft", "wip", "exploring", "idea":
            return "fm-status-amber"
        case "archived", "deprecated", "superseded", "cancelled", "rejected", "frozen":
            return "fm-status-muted"
        default:
            return "fm-status-neutral"
        }
    }

    nonisolated private static func relatedDisplayName(_ path: String) -> String {
        let parts = path.split(separator: "/").filter { $0 != "." && $0 != ".." }
        guard let last = parts.last else { return path }
        let file = String(last)
        if file.caseInsensitiveCompare("README.md") == .orderedSame, parts.count >= 2 {
            return "\(parts[parts.count - 2])/README"
        }
        return (file as NSString).deletingPathExtension
    }

    // MARK: - Footnotes extraction

    private struct FootnoteSet {
        var order: [String] = []
        var definitions: [String: String] = [:]
    }

    nonisolated private static let footnoteDefRegex = try! NSRegularExpression(
        pattern: #"^\[\^([^\]\s]+)\]:[ \t]*(.*)$"#)
    nonisolated private static let footnoteRefRegex = try! NSRegularExpression(
        pattern: #"\[\^([^\]\s]+)\]"#)

    /// Extract top-level `[^id]: text` footnote definitions outside fenced code blocks
    /// so we can render clickable superscript links and a bottom footnotes list.
    nonisolated private static func extractFootnotes(from body: String) -> (String, FootnoteSet) {
        guard body.contains("[^") else { return (body, FootnoteSet()) }
        let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var kept: [String] = []
        var defs: [String: String] = [:]
        var order: [String] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inFence {
                if let (ch, len) = fenceOpening(trimmed) {
                    inFence = true; fenceChar = ch; fenceLen = len
                    kept.append(line); i += 1; continue
                }
            } else {
                if isFenceClosing(trimmed, char: fenceChar, minLen: fenceLen) {
                    inFence = false
                }
                kept.append(line); i += 1; continue
            }

            let ns = line as NSString
            if let m = footnoteDefRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let id = ns.substring(with: m.range(at: 1))
                var content = ns.substring(with: m.range(at: 2))
                // Replace definition lines with blank lines to preserve exact line numbers!
                kept.append("")
                i += 1
                while i < lines.count {
                    let cont = lines[i]
                    if cont.hasPrefix("    ") || cont.hasPrefix("\t") {
                        content += " " + cont.trimmingCharacters(in: .whitespaces)
                        kept.append("")
                        i += 1
                    } else {
                        break
                    }
                }
                if defs[id] == nil { order.append(id) }
                defs[id] = content
            } else {
                kept.append(line)
                i += 1
            }
        }
        return (kept.joined(separator: "\n"), FootnoteSet(order: order, definitions: defs))
    }

    nonisolated private static func fenceOpening(_ trimmed: String) -> (Character, Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix { $0 == first }.count
        guard count >= 3 else { return nil }
        if first == "`", trimmed.dropFirst(count).contains("`") { return nil }
        return (first, count)
    }

    nonisolated private static func isFenceClosing(_ trimmed: String, char: Character, minLen: Int) -> Bool {
        guard trimmed.first == char else { return false }
        let count = trimmed.prefix { $0 == char }.count
        return count >= minLen && trimmed.dropFirst(count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    nonisolated private static func renderFootnotesSection(_ set: FootnoteSet, options: Options) -> String {
        var out = "<section class=\"folio-footnotes\"><hr><ol>\n"
        for id in set.order {
            guard let text = set.definitions[id] else { continue }
            let doc = Document(parsing: text)
            let subLines = splitCommonMarkLines(text)
            var sub = HTMLVisitor(options: options, bodyLineOffset: 0, lineStarts: [], sourceLines: subLines, footnoteOrder: [])
            let inner = sub.renderDocument(doc)
            let safeID = escapeAttr(id)
            out += "<li id=\"fn-\(safeID)\">\(inner)<a class=\"fn-back\" href=\"#fnref-\(safeID)\">↩</a></li>\n"
        }
        out += "</ol></section>\n"
        return out
    }

    // MARK: - Line offset table

    nonisolated private static func computeLineStartOffsets(in body: String, baseOffset: Int) -> [Int] {
        var starts: [Int] = [baseOffset]
        let ns = body as NSString
        var i = 0
        while i < ns.length {
            let c = ns.character(at: i)
            if c == 0x0A {
                starts.append(baseOffset + i + 1)
                i += 1
            } else if c == 0x0D {
                if i + 1 < ns.length && ns.character(at: i + 1) == 0x0A {
                    starts.append(baseOffset + i + 2)
                    i += 2
                } else {
                    starts.append(baseOffset + i + 1)
                    i += 1
                }
            } else {
                i += 1
            }
        }
        return starts
    }

    nonisolated private static func plainText(of markup: Markup) -> String {
        var out = ""
        for child in markup.children {
            if let t = child as? Markdown.Text { out += t.string }
            else if let c = child as? Markdown.InlineCode { out += c.code }
            else if child is Markdown.SoftBreak || child is Markdown.LineBreak { out += " " }
            else { out += plainText(of: child) }
        }
        return out
    }

    // MARK: - AST Visitor

    private struct HTMLVisitor {
        let options: Options
        let bodyLineOffset: Int
        let lineStarts: [Int]
        let sourceLines: [String]
        let footnoteOrder: [String]
        var usedSlugs: Set<String> = []
        var headings: [HeadingInfo] = []
        var hasMermaid = false
        private var emittedDeletedKeys: Set<Int> = []

        mutating func renderDocument(_ doc: Document) -> String {
            var out = ""
            if let overlay = options.diffOverlay, let topDeleted = overlay.deletedBeforeLine[0] {
                emittedDeletedKeys.insert(0)
                out += renderDeletedChunks(topDeleted)
            }
            for child in doc.children {
                out += renderBlock(child)
            }
            if let overlay = options.diffOverlay {
                // Emit any remaining deleted chunks (e.g. deletions at EOF)
                for key in overlay.deletedBeforeLine.keys.sorted() where !emittedDeletedKeys.contains(key) {
                    if let chunks = overlay.deletedBeforeLine[key] {
                        out += renderDeletedChunks(chunks)
                    }
                }
            }
            return out
        }

        private mutating func takeDeletedChunksBefore(lineStart: Int) -> [String] {
            guard let overlay = options.diffOverlay, lineStart > 0 else { return [] }
            var out: [String] = []
            for key in overlay.deletedBeforeLine.keys.sorted() where key > 0 && key <= lineStart && !emittedDeletedKeys.contains(key) {
                emittedDeletedKeys.insert(key)
                if let chunks = overlay.deletedBeforeLine[key] {
                    out.append(contentsOf: chunks)
                }
            }
            return out
        }

        private mutating func renderDeletedChunks(_ chunks: [String]) -> String {
            var out = ""
            for chunk in chunks {
                let rendered = renderMarkdownFragment(chunk)
                out += "<div class=\"folio-diff-del-block\">\(rendered)</div>\n"
            }
            return out
        }

        private mutating func renderMarkdownFragment(_ markdown: String) -> String {
            let subDoc = Document(parsing: markdown)
            var sub = HTMLVisitor(
                options: Options(
                    lineBreaks: options.lineBreaks,
                    loadRemoteImages: options.loadRemoteImages,
                    repoRoot: options.repoRoot,
                    showInlineTitle: false,
                    documentTitle: nil,
                    diffOverlay: nil,
                    backlinks: []
                ),
                bodyLineOffset: 0,
                lineStarts: [],
                sourceLines: MarkdownHTMLRenderer.splitCommonMarkLines(markdown),
                footnoteOrder: []
            )
            var html = ""
            for child in subDoc.children {
                html += sub.renderBlock(child)
            }
            return html.isEmpty ? "<p>\(escapeHTML(markdown))</p>" : html
        }

        /// Word-level HTML-preserving diff for paired modified paragraphs so the reader
        /// immediately spots exact changed words in the same rich typography.
        private func diffRenderedInlines(oldHTML: String, newHTML: String) -> (delHTML: String, insHTML: String) {
            let oldTokens = Self.tokenizeHTML(oldHTML)
            let newTokens = Self.tokenizeHTML(newHTML)
            let diff = newTokens.difference(from: oldTokens)

            var removedIndices: Set<Int> = []
            var insertedIndices: Set<Int> = []
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removedIndices.insert(offset)
                case .insert(let offset, _, _): insertedIndices.insert(offset)
                }
            }

            func wrap(_ tokens: [String], marked: Set<Int>, tag: String, cls: String) -> String {
                var out = ""
                var inSpan = false
                for (i, tok) in tokens.enumerated() {
                    let isTag = tok.hasPrefix("<") && tok.hasSuffix(">")
                    let isSpace = tok.allSatisfy(\.isWhitespace)
                    let want = !isTag && marked.contains(i)
                    if isTag {
                        if inSpan { out += "</\(tag)>"; inSpan = false }
                        out += tok
                    } else if want {
                        if !inSpan { out += "<\(tag) class=\"\(cls)\">"; inSpan = true }
                        out += tok
                    } else if isSpace && inSpan {
                        // Keep adjacent marked words joined into a single clean highlight span
                        let nextMarked = (i + 1 < tokens.count)
                            && !(tokens[i + 1].hasPrefix("<") && tokens[i + 1].hasSuffix(">"))
                            && marked.contains(i + 1)
                        if nextMarked {
                            out += tok
                        } else {
                            out += "</\(tag)>"; inSpan = false
                            out += tok
                        }
                    } else {
                        if inSpan { out += "</\(tag)>"; inSpan = false }
                        out += tok
                    }
                }
                if inSpan { out += "</\(tag)>" }
                return out
            }

            return (
                wrap(oldTokens, marked: removedIndices, tag: "del", cls: "diff-word-del"),
                wrap(newTokens, marked: insertedIndices, tag: "ins", cls: "diff-word-ins")
            )
        }

        private static func tokenizeHTML(_ html: String) -> [String] {
            var tokens: [String] = []
            var i = html.startIndex
            while i < html.endIndex {
                if html[i] == "<", let close = html[i...].firstIndex(of: ">") {
                    let next = html.index(after: close)
                    tokens.append(String(html[i..<next]))
                    i = next
                } else if html[i].isWhitespace {
                    var j = html.index(after: i)
                    while j < html.endIndex && html[j].isWhitespace { j = html.index(after: j) }
                    tokens.append(String(html[i..<j]))
                    i = j
                } else {
                    var j = html.index(after: i)
                    while j < html.endIndex && html[j] != "<" && !html[j].isWhitespace { j = html.index(after: j) }
                    tokens.append(String(html[i..<j]))
                    i = j
                }
            }
            return tokens
        }

        private func lineAttrs(for node: Markup) -> (start: Int, end: Int, attrString: String, diffClass: String) {
            guard let range = node.range else { return (0, 0, "", "") }
            let start = range.lowerBound.line + bodyLineOffset
            let end = range.upperBound.line + bodyLineOffset
            var diffClass = ""
            if let overlay = options.diffOverlay, !overlay.addedLines.isEmpty {
                for line in start...end where overlay.addedLines.contains(line) {
                    diffClass = " folio-diff-added"
                    break
                }
            }
            return (start, end, " data-line-start=\"\(start)\" data-line-end=\"\(end)\"", diffClass)
        }

        mutating func renderBlock(_ node: Markup) -> String {
            let info = lineAttrs(for: node)
            let deletedChunks = takeDeletedChunksBefore(lineStart: info.start)

            // Paired modified paragraph: render both sides in rich prose with word-level
            // <del>/<ins> highlights joined into one tight hunk.
            if let para = node as? Markdown.Paragraph,
               !info.diffClass.isEmpty,
               deletedChunks.count == 1 {
                let subDoc = Document(parsing: deletedChunks[0])
                let subChildren = Array(subDoc.children)
                if subChildren.count == 1, let oldPara = subChildren.first as? Markdown.Paragraph {
                    var oldVisitor = HTMLVisitor(
                        options: options,
                        bodyLineOffset: 0,
                        lineStarts: [],
                        sourceLines: MarkdownHTMLRenderer.splitCommonMarkLines(deletedChunks[0]),
                        footnoteOrder: footnoteOrder
                    )
                    let oldInner = oldVisitor.renderInlines(oldPara.children, preserveBreaks: shouldPreserveLineBreaks(in: oldPara))
                    let newInner = renderInlines(para.children, preserveBreaks: shouldPreserveLineBreaks(in: para))
                    let (delHTML, insHTML) = diffRenderedInlines(oldHTML: oldInner, newHTML: newInner)
                    return """
                    <div class="folio-diff-hunk">
                    <p class="folio-diff-del-block">\(delHTML)</p>
                    <p\(info.attrString) class="folio-diff-added">\(insHTML)</p>
                    </div>
                    """
                }
            }

            let deletedBefore = renderDeletedChunks(deletedChunks)

            let html: String
            switch node {
            case let heading as Markdown.Heading:
                let title = MarkdownHTMLRenderer.plainText(of: heading).trimmingCharacters(in: .whitespacesAndNewlines)
                let slug = MarkdownHTMLRenderer.uniqueSlug(for: title, used: &usedSlugs)
                let bodyLine = heading.range?.lowerBound.line ?? 1
                let anchor = lineStarts.indices.contains(bodyLine - 1) ? lineStarts[bodyLine - 1] : 0
                headings.append(HeadingInfo(level: heading.level, title: title, slug: slug, line: info.start, anchor: anchor))
                let inner = renderInlines(heading.children, preserveBreaks: false)
                let cls = info.diffClass.isEmpty ? "" : " class=\"\(info.diffClass.trimmingCharacters(in: .whitespaces))\""
                html = "<h\(heading.level) id=\"\(escapeAttr(slug))\" data-anchor=\"\(anchor)\"\(info.attrString)\(cls)>\(inner)</h\(heading.level)>\n"

            case let para as Markdown.Paragraph:
                let paraChildren = Array(para.children)
                if paraChildren.count == 1, let img = paraChildren.first as? Markdown.Image {
                    let rendered = renderImage(img)
                    let cls = "folio-figure\(info.diffClass)"
                    if rendered.hasPrefix("<img "), let caption = Self.figureCaption(for: img) {
                        html = "<figure\(info.attrString) class=\"\(cls)\">\(rendered)<figcaption>\(escapeHTML(caption))</figcaption></figure>\n"
                    } else {
                        html = "<figure\(info.attrString) class=\"\(cls)\">\(rendered)</figure>\n"
                    }
                } else {
                    let preserve = shouldPreserveLineBreaks(in: para)
                    let inner = renderInlines(para.children, preserveBreaks: preserve)
                    let cls = info.diffClass.isEmpty ? "" : " class=\"\(info.diffClass.trimmingCharacters(in: .whitespaces))\""
                    html = "<p\(info.attrString)\(cls)>\(inner)</p>\n"
                }

            case let code as Markdown.CodeBlock:
                html = renderCodeBlock(code, info: info)

            case let quote as Markdown.BlockQuote:
                html = renderBlockQuote(quote, info: info)

            case let list as Markdown.UnorderedList:
                let listItems = Array(list.listItems)
                let isTaskList = listItems.contains { $0.checkbox != nil }
                let isSpacious = Self.isSpaciousList(listItems)
                var classes: [String] = []
                if isTaskList { classes.append("task-list") }
                if isSpacious { classes.append("list-spacious") }
                if !info.diffClass.isEmpty { classes.append(info.diffClass.trimmingCharacters(in: .whitespaces)) }
                let clsAttr = classes.isEmpty ? "" : " class=\"\(classes.joined(separator: " "))\""
                var items = ""
                for item in listItems { items += renderListItem(item) }
                html = "<ul\(info.attrString)\(clsAttr)>\n\(items)</ul>\n"

            case let list as Markdown.OrderedList:
                let listItems = Array(list.listItems)
                let startAttr = list.startIndex != 1 ? " start=\"\(list.startIndex)\"" : ""
                var classes: [String] = []
                if Self.isSpaciousList(listItems) { classes.append("list-spacious") }
                if !info.diffClass.isEmpty { classes.append(info.diffClass.trimmingCharacters(in: .whitespaces)) }
                let clsAttr = classes.isEmpty ? "" : " class=\"\(classes.joined(separator: " "))\""
                var items = ""
                for item in listItems { items += renderListItem(item) }
                html = "<ol\(startAttr)\(info.attrString)\(clsAttr)>\n\(items)</ol>\n"

            case let table as Markdown.Table:
                html = renderTable(table, info: info)

            case is Markdown.ThematicBreak:
                html = "<hr\(info.attrString)>\n"

            case let htmlBlock as Markdown.HTMLBlock:
                html = sanitizeHTML(htmlBlock.rawHTML) + "\n"

            default:
                var inner = ""
                for child in node.children { inner += renderBlock(child) }
                html = inner
            }

            return deletedBefore + html
        }

        private static func isSpaciousList(_ items: [Markdown.ListItem]) -> Bool {
            guard !items.isEmpty else { return false }
            if items.contains(where: { Array($0.children).count > 1 }) { return true }
            let totalChars = items.reduce(0) { $0 + MarkdownHTMLRenderer.plainText(of: $1).count }
            return (totalChars / items.count) >= 85
        }

        private mutating func renderListItem(_ item: Markdown.ListItem) -> String {
            let info = lineAttrs(for: item)
            let deletedBefore = renderDeletedChunks(takeDeletedChunksBefore(lineStart: info.start))
            var classes: [String] = []
            if item.checkbox != nil { classes.append("task-item") }
            if !info.diffClass.isEmpty { classes.append(info.diffClass.trimmingCharacters(in: .whitespaces)) }
            let clsAttr = classes.isEmpty ? "" : " class=\"\(classes.joined(separator: " "))\""

            var inner = ""
            if let cb = item.checkbox {
                let checked = cb == .checked ? " checked" : ""
                inner += "<input class=\"folio-checkbox\" type=\"checkbox\" disabled\(checked)> "
            }

            // Tight list items with a single Paragraph don't need extra <p> vertical margins
            let children = Array(item.children)
            if children.count == 1, let p = children.first as? Markdown.Paragraph {
                inner += "<span class=\"task-label\">" + renderInlines(p.children, preserveBreaks: shouldPreserveLineBreaks(in: p)) + "</span>"
            } else {
                for child in children {
                    inner += renderBlock(child)
                }
            }
            return deletedBefore + "<li\(info.attrString)\(clsAttr)>\(inner)</li>\n"
        }

        private mutating func renderBlockQuote(_ quote: Markdown.BlockQuote,
                                               info: (start: Int, end: Int, attrString: String, diffClass: String)) -> String {
            let children = Array(quote.children)
            // Detect GitHub/Obsidian callouts: first paragraph starts with `[!KIND] optional title`
            if let firstPara = children.first as? Markdown.Paragraph,
               let callout = parseCalloutHeader(firstPara) {
                var body = ""
                if !callout.remainderHTML.isEmpty {
                    body += "<p>\(callout.remainderHTML)</p>\n"
                }
                for child in children.dropFirst() {
                    body += renderBlock(child)
                }
                let kindClass = calloutClass(callout.kind)
                let title = callout.title.isEmpty ? callout.kind.capitalized : callout.title
                return """
                <aside class="folio-callout \(kindClass)\(info.diffClass)"\(info.attrString)>
                <div class="callout-title">\(escapeHTML(title))</div>
                <div class="callout-body">\(body)</div>
                </aside>
                """
            }
            var inner = ""
            for child in children { inner += renderBlock(child) }
            let cls = info.diffClass.trimmingCharacters(in: .whitespaces)
            let clsAttr = cls.isEmpty ? "" : " class=\"\(cls)\""
            return "<blockquote\(info.attrString)\(clsAttr)>\n\(inner)</blockquote>\n"
        }

        private func parseCalloutHeader(_ para: Markdown.Paragraph) -> (kind: String, title: String, remainderHTML: String)? {
            let full = MarkdownHTMLRenderer.plainText(of: para)
            guard full.hasPrefix("[!") else { return nil }
            let lines = full.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard let firstLine = lines.first else { return nil }
            let s = String(firstLine)
            guard let close = s.firstIndex(of: "]") else { return nil }
            let kind = String(s[s.index(s.startIndex, offsetBy: 2)..<close]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !kind.isEmpty, kind.allSatisfy({ $0.isLetter || $0 == "-" }) else { return nil }
            let title = String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            let remainder = lines.count > 1 ? escapeHTML(String(lines[1])).replacingOccurrences(of: "\n", with: "<br>") : ""
            return (kind, title, remainder)
        }

        private func calloutClass(_ kind: String) -> String {
            switch kind {
            case "warning", "caution", "attention": return "callout-warn"
            case "danger", "error", "bug":           return "callout-danger"
            case "success", "check", "done":         return "callout-success"
            case "tip", "hint", "important":         return "callout-tip"
            case "question", "faq", "help":          return "callout-question"
            default:                                 return "callout-note"
            }
        }

        private mutating func renderCodeBlock(_ code: Markdown.CodeBlock,
                                              info: (start: Int, end: Int, attrString: String, diffClass: String)) -> String {
            let lang = (code.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var raw = code.code
            if raw.hasSuffix("\n") { raw.removeLast() }

            if lang.lowercased() == "mermaid" {
                hasMermaid = true
                return """
                <div class="mermaid-block\(info.diffClass)"\(info.attrString)>
                <div class="code-header"><span class="code-lang">mermaid</span><button class="copy-code-btn" type="button" data-copy>Copy</button></div>
                <pre class="mermaid">\(escapeHTML(raw))</pre>
                <pre class="mermaid-source" hidden>\(escapeHTML(raw))</pre>
                </div>
                """
            }

            let lowerLang = lang.lowercased()
            let isExplicitPlain = lowerLang.isEmpty || ["text", "txt", "plain", "plaintext", "ascii", "diagram"].contains(lowerLang)
            let isASCIIDiagram = Self.looksLikeASCIIDiagram(raw, isPlain: isExplicitPlain)
            // Never run heuristic syntax highlighting on unlabeled or plaintext blocks:
            // English words like `in`, `private`, `public` and port numbers turn into visual noise.
            let highlighted = (isExplicitPlain || isASCIIDiagram)
                ? escapeHTML(raw)
                : CodeHighlighter.highlightHTML(raw, language: lang)
            let preClass = isASCIIDiagram ? " class=\"ascii-diagram\"" : ""

            if lang.isEmpty {
                return """
                <div class="code-block code-block-plain\(info.diffClass)"\(info.attrString)>
                <button class="copy-code-btn copy-code-floating" type="button" data-copy>Copy</button>
                <pre\(preClass)><code>\(highlighted)</code></pre>
                </div>
                """
            }

            return """
            <div class="code-block\(info.diffClass)"\(info.attrString)>
            <div class="code-header"><span class="code-lang">\(escapeHTML(lang))</span><button class="copy-code-btn" type="button" data-copy>Copy</button></div>
            <pre\(preClass)><code>\(highlighted)</code></pre>
            </div>
            """
        }

        private static func looksLikeASCIIDiagram(_ raw: String, isPlain: Bool) -> Bool {
            if raw.contains(where: { "┌┐└┘│─├┤┬┴┼╔╗╚╝║═".contains($0) }) { return true }
            guard isPlain else { return false }
            let lines = raw.split(separator: "\n")
            guard lines.count >= 3 else { return false }
            let hasArrows = raw.contains("->") || raw.contains("-->") || raw.contains("<--") || raw.contains("+--") || raw.contains("--+")
            let verticalLines = lines.filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed == "|" || trimmed == "v" || trimmed.hasPrefix("| ") || trimmed.hasPrefix("+--")
            }.count
            return hasArrows || verticalLines >= 2
        }

        private mutating func renderTable(_ table: Markdown.Table,
                                          info: (start: Int, end: Int, attrString: String, diffClass: String)) -> String {
            let alignments = table.columnAlignments
            func alignAttr(_ col: Int) -> String {
                guard alignments.indices.contains(col), let a = alignments[col] else { return "" }
                switch a {
                case .left:   return " style=\"text-align:left\""
                case .center: return " style=\"text-align:center\""
                case .right:  return " style=\"text-align:right\""
                }
            }

            var out = "<div class=\"table-outer\(info.diffClass)\"\(info.attrString)><div class=\"table-wrap\"><table>\n<thead><tr>"
            for (idx, cell) in table.head.cells.enumerated() {
                out += "<th\(alignAttr(idx))>\(renderInlines(cell.children, preserveBreaks: false))</th>"
            }
            out += "</tr></thead>\n<tbody>\n"
            for row in table.body.rows {
                let rowInfo = lineAttrs(for: row)
                let rowCls = rowInfo.diffClass.trimmingCharacters(in: .whitespaces)
                let rowClsAttr = rowCls.isEmpty ? "" : " class=\"\(rowCls)\""
                out += "<tr\(rowInfo.attrString)\(rowClsAttr)>"
                for (idx, cell) in row.cells.enumerated() {
                    out += "<td\(alignAttr(idx))>\(renderInlines(cell.children, preserveBreaks: false))</td>"
                }
                out += "</tr>\n"
            }
            out += "</tbody>\n</table></div></div>\n"
            return out
        }

        // MARK: - Smart line break heuristic

        private func shouldPreserveLineBreaks(in para: Markdown.Paragraph) -> Bool {
            switch options.lineBreaks {
            case .preserve: return true
            case .reflow:   return false
            case .auto:
                // Inspect the lines separated by SoftBreak: hard-wrapped prose has
                // long non-final lines AND continuations mostly starting lowercase.
                var lines: [String] = [""]
                for child in para.children {
                    if child is Markdown.SoftBreak { lines.append("") }
                    else { lines[lines.count - 1] += MarkdownHTMLRenderer.plainText(of: child) }
                }
                guard lines.count >= 2 else { return false }
                let nonFinal = lines.dropLast()
                let continuations = lines.dropFirst()
                let allLong = nonFinal.allSatisfy { $0.count >= 55 }
                let lowerCont = continuations.filter { line in
                    line.trimmingCharacters(in: .whitespaces).first?.isLowercase == true
                }.count
                let looksWrapped = allLong && lowerCont * 2 >= continuations.count
                return !looksWrapped
            }
        }

        // MARK: - Inlines

        private mutating func renderInlines(_ children: MarkupChildren, preserveBreaks: Bool) -> String {
            var out = ""
            for child in children {
                out += renderInline(child, preserveBreaks: preserveBreaks)
            }
            return out
        }

        private mutating func renderInline(_ node: Markup, preserveBreaks: Bool) -> String {
            switch node {
            case let text as Markdown.Text:
                return MarkdownHTMLRenderer.renderInlineTextExtensions(text.string, footnoteOrder: footnoteOrder)

            case is Markdown.SoftBreak:
                return preserveBreaks ? "<br>\n" : " "

            case is Markdown.LineBreak:
                return "<br>\n"

            case let emph as Markdown.Emphasis:
                return "<em>\(renderInlines(emph.children, preserveBreaks: preserveBreaks))</em>"

            case let strong as Markdown.Strong:
                return "<strong>\(renderInlines(strong.children, preserveBreaks: preserveBreaks))</strong>"

            case let strike as Markdown.Strikethrough:
                let inner = renderInlines(strike.children, preserveBreaks: preserveBreaks)
                if isDoubleTildeStrikethrough(strike) {
                    return "<del>\(inner)</del>"
                }
                return "~\(inner)~"

            case let code as Markdown.InlineCode:
                return renderInlineCode(code.code)

            case let link as Markdown.Link:
                let dest = link.destination ?? ""
                let inner = renderInlines(link.children, preserveBreaks: preserveBreaks)
                let titleAttr = link.title.map { " title=\"\(escapeAttr($0))\"" } ?? ""
                if isUnsafeScheme(dest) { return inner }
                let isExternal = dest.hasPrefix("https://") || dest.hasPrefix("http://")
                let isFragment = dest.hasPrefix("#")
                let hasScheme = dest.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) != nil
                let href = (isFragment || hasScheme) ? dest : MarkdownHTMLRenderer.localLinkURL(dest)
                let clsAttr = isExternal ? " class=\"ext-link\"" : ""
                return "<a href=\"\(escapeAttr(href))\"\(clsAttr)\(titleAttr)>\(inner)</a>"

            case let img as Markdown.Image:
                return renderImage(img)

            case let raw as Markdown.InlineHTML:
                return sanitizeHTML(raw.rawHTML)

            default:
                return renderInlines(node.children, preserveBreaks: preserveBreaks)
            }
        }

        /// Only `~~text~~` renders as `<del>`; single-tilde pairs like `~$23k (~$276k/yr)`
        /// are common approximations in technical docs and stay literal.
        private func isDoubleTildeStrikethrough(_ strike: Markdown.Strikethrough) -> Bool {
            guard let loc = strike.range?.lowerBound,
                  loc.line >= 1, loc.line <= sourceLines.count,
                  loc.column >= 1 else {
                return true
            }
            let bytes = Array(sourceLines[loc.line - 1].utf8)
            var idx = loc.column - 1
            guard idx < bytes.count else { return true }
            // In certain constructs (escaped \| in tables, multi-line links, indented
            // continuations) cmark-gfm's byte column can lag behind the opening '~';
            // advance to the next tilde run on the line and default to <del> if absent.
            if bytes[idx] != 0x7E {
                while idx < bytes.count && bytes[idx] != 0x7E { idx += 1 }
                guard idx < bytes.count else { return true }
            }
            return idx + 1 < bytes.count && bytes[idx + 1] == 0x7E
        }

        /// Inline code span — upgrades to a clickable repo code reference if the
        /// text names a real file (optionally with `:line`) inside the open repo!
        private func renderInlineCode(_ code: String) -> String {
            let sizeClass = (code.count <= 32 && !code.contains("\n")) ? " class=\"code-nowrap\"" : " class=\"code-long\""
            if let ref = resolveRepoCodeRef(code) {
                var comps = URLComponents()
                comps.scheme = "folio"
                comps.host = "code-ref"
                var items = [URLQueryItem(name: "path", value: ref.url.path)]
                if let line = ref.line { items.append(URLQueryItem(name: "line", value: String(line))) }
                comps.queryItems = items
                let href = comps.string ?? ""
                return "<a class=\"code-ref\" href=\"\(escapeAttr(href))\" title=\"Open \(escapeAttr(ref.displayPath))\"><code>\(escapeHTML(code))</code></a>"
            }
            return "<code\(sizeClass)>\(escapeHTML(code))</code>"
        }

        private func resolveRepoCodeRef(_ raw: String) -> (url: URL, line: Int?, displayPath: String)? {
            guard let root = options.repoRoot else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.contains(" "), !trimmed.contains("://"),
                  trimmed.contains("/") || trimmed.contains(".") else { return nil }

            // Parse optional `:line` or `:line-end` suffix
            var pathPart = trimmed
            var lineNum: Int?
            if let colon = trimmed.lastIndex(of: ":") {
                let tail = String(trimmed[trimmed.index(after: colon)...])
                let firstNum = tail.split(separator: "-").first.flatMap { Int($0) }
                if let n = firstNum, n > 0 {
                    pathPart = String(trimmed[..<colon])
                    lineNum = n
                }
            }
            guard !pathPart.isEmpty, !pathPart.hasPrefix("/"), !pathPart.contains("..") else { return nil }

            let fm = FileManager.default
            // Try note-relative first, then repo-root-relative
            var candidates: [URL] = []
            if let noteDir = options.noteURL?.deletingLastPathComponent() {
                candidates.append(noteDir.appendingPathComponent(pathPart).standardizedFileURL)
            }
            candidates.append(root.appendingPathComponent(pathPart).standardizedFileURL)

            let rootReal = root.resolvingSymlinksInPath().path
            for candidate in candidates {
                let real = candidate.resolvingSymlinksInPath().path
                guard real == rootReal || real.hasPrefix(rootReal + "/") else { continue }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                    return (candidate, lineNum, pathPart)
                }
            }
            return nil
        }

        private static func figureCaption(for img: Markdown.Image) -> String? {
            let raw = (img.title?.isEmpty == false ? img.title! : MarkdownHTMLRenderer.plainText(of: img))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            let lower = raw.lowercased()
            let generic: Set<String> = ["image", "img", "screenshot", "photo", "picture", "figure"]
            if generic.contains(lower) { return nil }
            if !lower.contains(" ") {
                let imageExts = [".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".avif", ".heic"]
                if imageExts.contains(where: { lower.hasSuffix($0) }) { return nil }
            }
            return raw
        }

        private func renderImage(_ img: Markdown.Image) -> String {
            let source = (img.source ?? "").trimmingCharacters(in: .whitespaces)
            let alt = MarkdownHTMLRenderer.plainText(of: img)
            guard !source.isEmpty else { return "" }

            let isRemote = source.hasPrefix("https://") || source.hasPrefix("http://")
            if isRemote {
                if !options.loadRemoteImages {
                    return "<span class=\"remote-img-blocked\" title=\"Remote images disabled in Settings\">🖼 \(escapeHTML(alt.isEmpty ? source : alt))</span>"
                }
                return "<img src=\"\(escapeAttr(source))\" alt=\"\(escapeAttr(alt))\" loading=\"lazy\">"
            }

            // Local image: resolve relative to note directory, then repo root → folio-file://
            let decoded = source.removingPercentEncoding ?? source
            var resolved: URL?
            if let noteDir = options.noteURL?.deletingLastPathComponent() {
                let c = noteDir.appendingPathComponent(decoded).standardizedFileURL
                if FileManager.default.fileExists(atPath: c.path) { resolved = c }
            }
            if resolved == nil, let root = options.repoRoot {
                let c = root.appendingPathComponent(decoded).standardizedFileURL
                if FileManager.default.fileExists(atPath: c.path) { resolved = c }
            }
            if let url = resolved {
                var comps = URLComponents()
                comps.scheme = "folio-file"
                comps.host = "local"
                comps.path = url.path
                // Bust WebKit's in-memory decoded image cache whenever an agent
                // overwrites an image (or symlink target) in place with the same filename.
                let freshURL = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
                if let vals = try? freshURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                    let mtimeMs = Int64(((vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000).rounded())
                    let size = vals.fileSize ?? 0
                    comps.queryItems = [URLQueryItem(name: "v", value: "\(mtimeMs)-\(size)")]
                }
                if let src = comps.string {
                    return "<img src=\"\(escapeAttr(src))\" alt=\"\(escapeAttr(alt))\">"
                }
            }
            return "<span class=\"remote-img-blocked\">🖼 \(escapeHTML(alt.isEmpty ? source : alt))</span>"
        }
    }

    /// Split strictly on CommonMark line endings (`\r\n`, `\n`, `\r`) so U+2028 or
    /// form feed never desyncs line indices from `cmark-gfm`'s 1-based `SourceLocation.line`.
    nonisolated private static func splitCommonMarkLines(_ text: String) -> [String] {
        var lines: [String] = []
        let utf8 = text.utf8
        var start = utf8.startIndex
        var i = start
        while i < utf8.endIndex {
            let b = utf8[i]
            if b == 0x0A { // \n
                lines.append(String(decoding: utf8[start..<i], as: UTF8.self))
                i = utf8.index(after: i)
                start = i
            } else if b == 0x0D { // \r or \r\n
                lines.append(String(decoding: utf8[start..<i], as: UTF8.self))
                i = utf8.index(after: i)
                if i < utf8.endIndex && utf8[i] == 0x0A {
                    i = utf8.index(after: i)
                }
                start = i
            } else {
                i = utf8.index(after: i)
            }
        }
        lines.append(String(decoding: utf8[start..<utf8.endIndex], as: UTF8.self))
        return lines
    }

    // MARK: - Inline Text Extensions (wikilinks, ==highlights==, #tags, [^footnotes])

    nonisolated private static let inlineExtRegex = try! NSRegularExpression(
        pattern: #"(\[\[[^\[\]\n]+\]\])|(==[^=\n]+==)|(\[\^[^\]\s]+\])"#)

    nonisolated static func renderInlineTextExtensions(_ raw: String, footnoteOrder: [String] = []) -> String {
        let ns = raw as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard full.length > 0 else { return "" }

        var out = ""
        var cursor = 0
        for match in inlineExtRegex.matches(in: raw, range: full) {
            if match.range.location > cursor {
                let plain = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                out += renderTagsInPlainText(plain)
            }
            if match.range(at: 1).location != NSNotFound {
                let token = ns.substring(with: match.range(at: 1))
                out += renderWikilink(String(token.dropFirst(2).dropLast(2)))
            } else if match.range(at: 2).location != NSNotFound {
                let token = ns.substring(with: match.range(at: 2))
                let inner = String(token.dropFirst(2).dropLast(2))
                out += "<mark>\(escapeHTML(inner))</mark>"
            } else if match.range(at: 3).location != NSNotFound {
                let token = ns.substring(with: match.range(at: 3))
                let id = String(token.dropFirst(2).dropLast(1))
                let label = footnoteOrder.firstIndex(of: id).map { String($0 + 1) } ?? id
                let safeID = escapeAttr(id)
                out += "<sup class=\"fn-ref\" id=\"fnref-\(safeID)\"><a href=\"#fn-\(safeID)\">\(escapeHTML(label))</a></sup>"
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < full.length {
            out += renderTagsInPlainText(ns.substring(from: cursor))
        }
        return out
    }

    nonisolated private static func renderWikilink(_ inner: String) -> String {
        let parts = inner.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let targetPart = String(parts[0])
        let alias = parts.count > 1 ? String(parts[1]) : nil
        let (path, heading) = DocumentLinkRouter.splitFragment(targetPart, decode: false)
        var comps = URLComponents()
        comps.scheme = "folio"
        comps.host = "wikilink"
        var items = [URLQueryItem(name: "target", value: path)]
        if let heading { items.append(URLQueryItem(name: "heading", value: heading)) }
        comps.queryItems = items
        let href = comps.string ?? ""
        let label = alias ?? targetPart
        return "<a class=\"wikilink\" href=\"\(escapeAttr(href))\">\(escapeHTML(label))</a>"
    }

    nonisolated private static func renderTagsInPlainText(_ text: String) -> String {
        guard text.contains("#") else { return escapeHTML(text) }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let matches = TagSyntax.regex.matches(in: text, range: full)
        guard !matches.isEmpty else { return escapeHTML(text) }

        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += escapeHTML(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            }
            let whole = ns.substring(with: m.range)
            out += "<span class=\"folio-tag\">\(escapeHTML(whole))</span>"
            cursor = NSMaxRange(m.range)
        }
        if cursor < full.length {
            out += escapeHTML(ns.substring(from: cursor))
        }
        return out
    }

    // MARK: - HTML Sanitization & Escaping

    nonisolated private static let dangerousTags = try! NSRegularExpression(
        pattern: #"(?is)<(script|style|iframe|object|embed|form|input|button|textarea|select|meta|base|link)\b[^>]*>.*?</\1>|<(script|style|iframe|object|embed|form|input|button|textarea|select|meta|base|link)\b[^>]*/?>"#,
        options: [])
    nonisolated private static let eventHandlers = try! NSRegularExpression(
        pattern: #"(?i)\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
        options: [])
    nonisolated private static let jsSchemeAttr = try! NSRegularExpression(
        pattern: #"(?i)(href|src)\s*=\s*["']\s*javascript:[^"']*["']"#,
        options: [])

    nonisolated static func sanitizeHTML(_ raw: String) -> String {
        var s = dangerousTags.stringByReplacingMatches(
            in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: "")
        s = eventHandlers.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        s = jsSchemeAttr.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1=\"#\"")
        return s
    }

    nonisolated private static func isUnsafeScheme(_ dest: String) -> Bool {
        let lower = dest.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("data:text/html")
    }

    nonisolated static func localLinkURL(_ rawRelative: String) -> String {
        var comps = URLComponents()
        comps.scheme = "folio"
        comps.host = "local"
        comps.queryItems = [URLQueryItem(name: "target", value: rawRelative)]
        return comps.string ?? rawRelative
    }

    nonisolated static func escapeHTML(_ text: String) -> String {
        CodeHighlighter.escapeHTML(text)
    }

    nonisolated static func escapeAttr(_ text: String) -> String {
        escapeHTML(text).replacingOccurrences(of: "'", with: "&#39;")
    }
}
