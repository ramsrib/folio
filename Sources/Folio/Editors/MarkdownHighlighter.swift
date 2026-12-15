import AppKit

/// Applies Live-Preview styling to a literal-Markdown `NSTextStorage`.
///
/// The text is never altered — only attributes are set, so the on-disk content
/// stays byte-for-byte identical. Syntax markers (`**`, `#`, `` ` ``, …) are
/// *dimmed* when the cursor is on another line and shown normally when the
/// cursor is on their line — Obsidian's "reveal on edit" behaviour. Wikilinks
/// and Markdown links also get a `.link` attribute so they're clickable.
enum MarkdownHighlighter {
    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }

    private static let heading    = rx("^(#{1,6})\\s+.*")
    private static let unordered  = rx("^\\s*([-*+])\\s+")
    private static let ordered    = rx("^\\s*(\\d+[.)])\\s+")
    private static let boldStars  = rx("\\*\\*([^*\\n]+)\\*\\*")
    private static let italicStar = rx("(?<!\\*)\\*(?!\\*)([^*\\n]+)\\*(?!\\*)")
    private static let boldUnderscores = rx(#"(?<![\p{L}\p{N}_])__([^_\n]+)__(?![\p{L}\p{N}_])"#)
    private static let italicUnderscore = rx(#"(?<![\p{L}\p{N}_])_([^_\n]+)_(?![\p{L}\p{N}_])"#)
    private static let strike     = rx("~~([^~\\n]+)~~")
    private static let mdLink     = rx("\\[([^\\]\\n]+)\\]\\(([^)\\n]+)\\)")
    private static let wiki       = rx("\\[\\[([^\\]\\n]+)\\]\\]")
    // Shared with the index — see TagSyntax. Highlighting a token the tag list
    // refuses to file is a lie about what the vault contains.
    private static let tag        = TagSyntax.regex
    private static let highlight  = rx("==([^=\\n]+)==")
    private static let task       = rx("^(\\s*[-*+]\\s+)(\\[[ xX]\\])(.*)$")

    static func apply(to storage: NSTextStorage, theme: Theme, cursorLine: NSRange,
                      resolveWikilink: (String) -> Bool) {
        let text = storage.string
        apply(to: storage, in: NSRange(location: 0, length: (text as NSString).length),
              context: CodeRanges(text), theme: theme, cursorLine: cursorLine, resolveWikilink: resolveWikilink)
    }

    /// The context comes from the same document revision. It retains the active
    /// fence, frontmatter and multiline spans even when they start before the
    /// requested range. The range covers whole TextKit paragraphs so paragraph
    /// style fixing stays within the caller's range.
    static func apply(to storage: NSTextStorage, in range: NSRange, context: CodeRanges,
                      theme: Theme, cursorLine: NSRange, resolveWikilink: (String) -> Bool) {
        guard range.length > 0 else { return }
        let text = storage.string
        let ns = text as NSString
        assert(ns.paragraphRange(for: range) == range)
        let writer = AttributeWriter(storage: storage, range: range, cursorLine: cursorLine, bodyColor: theme.text)

        storage.beginEditing()
        defer { storage.endEditing() }

        storage.setAttributes(theme.baseAttributes, range: range)

        // YAML has its own styling and is excluded from all Markdown rules.
        if let frontmatter = context.frontmatter {
            let metadata = NSIntersectionRange(range, frontmatter)
            if metadata.length > 0 { styleFrontmatter(writer, ns, metadata, theme) }
        }
        let start = max(range.location, context.frontmatter?.upperBound ?? 0)
        guard start < range.upperBound else { return }
        let content = NSRange(location: start, length: range.upperBound - start)
        let matches = matchingLines(in: ns, covering: content)
        let excluded = context.excluded
        let blockCode = context.blockRanges

        ns.enumerateSubstrings(in: content, options: .byLines) { sub, lineRange, _, _ in
            guard !CodeRanges.overlaps(lineRange, blockCode) else { return }
            let line = sub ?? ns.substring(with: lineRange)
            let lineNS = NSRange(location: 0, length: (line as NSString).length)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let m = heading.firstMatch(in: line, range: lineNS) {
                let level = m.range(at: 1).length
                writer.addAttribute(.font, value: theme.heading(level), range: lineRange)
                writer.mark(NSRange(location: lineRange.location, length: min(level + 1, lineRange.length)))
            } else if let m = task.firstMatch(in: line, range: lineNS) {
                let g1 = m.range(at: 1), g2 = m.range(at: 2), g3 = m.range(at: 3)
                writer.mark(NSRange(location: lineRange.location, length: g1.length + g2.length))
                let checked = ns.substring(
                    with: NSRange(location: lineRange.location + g2.location + 1, length: 1)).lowercased() == "x"
                if checked {
                    writer.addAttribute(.foregroundColor, value: Theme.accent,
                        range: NSRange(location: lineRange.location + g2.location, length: g2.length))
                    if g3.length > 0 {
                        writer.addAttributes(
                            [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: Theme.marker],
                            range: NSRange(location: lineRange.location + g3.location, length: g3.length))
                    }
                }
            } else if trimmed.hasPrefix(">") {
                writer.addAttribute(.foregroundColor, value: theme.secondary, range: lineRange)
            } else if let m = unordered.firstMatch(in: line, range: lineNS) {
                let r = m.range(at: 1)
                writer.mark(NSRange(location: lineRange.location + r.location, length: r.length))
            } else if let m = ordered.firstMatch(in: line, range: lineNS) {
                let r = m.range(at: 1)
                writer.addAttribute(.foregroundColor, value: Theme.accent,
                    range: NSRange(location: lineRange.location + r.location, length: r.length))
            }
        }

        // The inline passes share the parser's boundaries, so syntax inside
        // a code example can't acquire decoration or a clickable target.
        let styles: [(NSRegularExpression, [NSAttributedString.Key: Any])] = [
            (boldStars, [.font: theme.bold]),
            (boldUnderscores, [.font: theme.bold]),
            (italicStar, [.font: theme.italic]),
            (italicUnderscore, [.font: theme.italic]),
            (strike, [.strikethroughStyle: NSUnderlineStyle.single.rawValue]),
            (highlight, [.backgroundColor: theme.inlineHighlight]),
        ]
        for (regex, attributes) in styles {
            inline(regex, writer, text, matches, excluded, attributes)
        }
        for span in context.inlineCode where NSIntersectionRange(span.whole, range).length > 0 {
            writer.addAttributes([.font: theme.mono, .backgroundColor: Theme.codeBg], range: span.body)
            writer.mark(NSRange(location: span.whole.location, length: span.body.location - span.whole.location))
            writer.mark(NSRange(location: span.body.upperBound, length: span.whole.upperBound - span.body.upperBound))
        }

        // Wikilinks: resolved (accent) vs unresolved (red); whole span clickable.
        wiki.enumerateMatches(in: text, options: .withTransparentBounds, range: matches) { m, _, _ in
            guard let m, NSIntersectionRange(m.range, range).length > 0,
                  !CodeRanges.overlaps(m.range, excluded) else { return }
            let whole = m.range, content = m.range(at: 1)
            let link = InlineMarkdown.Wikilink(ns.substring(with: content))
            let resolved = (link.target.isEmpty && link.heading != nil) || resolveWikilink(link.target)
            writer.addAttribute(.foregroundColor, value: resolved ? Theme.accent : Theme.unresolved, range: content)
            if let url = link.url { writer.addAttribute(.link, value: url, range: whole) }
            writer.mark(NSRange(location: whole.location, length: 2))              // [[
            writer.mark(NSRange(location: NSMaxRange(whole) - 2, length: 2))       // ]]
        }

        // Markdown links: text styled + clickable, brackets/url dimmed.
        mdLink.enumerateMatches(in: text, options: .withTransparentBounds, range: matches) { m, _, _ in
            guard let m else { return }
            let whole = m.range, label = m.range(at: 1), dest = m.range(at: 2)
            let opening = NSRange(location: whole.location, length: label.location - whole.location)
            let trailing = NSRange(location: NSMaxRange(label), length: NSMaxRange(whole) - NSMaxRange(label))
            guard !CodeRanges.overlaps(whole, context.nonProse),
                  !CodeRanges.overlaps(opening, excluded),
                  !CodeRanges.overlaps(trailing, excluded) else { return }
            writer.addAttributes([.foregroundColor: Theme.accent,
                                   .underlineStyle: NSUnderlineStyle.single.rawValue], range: label)
            if let url = URL(string: ns.substring(with: dest)) { writer.addAttribute(.link, value: url, range: label) }
            writer.mark(opening)
            writer.mark(trailing)
        }

        tag.enumerateMatches(in: text, options: .withTransparentBounds, range: matches) { m, _, _ in
            guard let m, !CodeRanges.overlaps(m.range, excluded) else { return }
            writer.addAttribute(.foregroundColor, value: Theme.accent, range: m.range)
        }

        for r in blockCode { writer.addAttributes([.font: theme.mono, .backgroundColor: Theme.codeBg], range: r) }
    }

    /// The inline patterns stop at LF. A TextKit paragraph may end earlier,
    /// for example at a lone CR, so include the rest of that Markdown line.
    static func matchingLines(in text: NSString, covering range: NSRange) -> NSRange {
        var start = range.location
        while start > 0, text.character(at: start - 1) != 10 { start -= 1 }
        var end = range.upperBound
        while end < text.length, end == 0 || text.character(at: end - 1) != 10 { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    // MARK: Frontmatter

    private static let yamlKey = rx("^\\s*(-\\s+)?[A-Za-z0-9_.-]+(?=:)")
    private static let yamlCommentRx = rx("(^|\\s)#[^\\n]*")

    /// Metadata styling: mono + dimmed base, keys tinted, YAML comments dimmest,
    /// and the `---` fences on the marker/reveal treatment like other syntax.
    private static func styleFrontmatter(_ writer: AttributeWriter, _ ns: NSString, _ fm: NSRange, _ theme: Theme) {
        writer.addAttributes([.font: theme.mono, .foregroundColor: theme.secondary], range: fm)
        ns.enumerateSubstrings(in: fm, options: .byLines) { sub, lineRange, _, _ in
            let line = sub ?? ns.substring(with: lineRange)
            let lineNS = NSRange(location: 0, length: (line as NSString).length)
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                writer.mark(lineRange)   // fences dim, reveal on cursor
                return
            }
            if let m = yamlKey.firstMatch(in: line, range: lineNS) {
                writer.addAttribute(.foregroundColor, value: Theme.accent,
                    range: NSRange(location: lineRange.location + m.range.location, length: m.range.length))
            }
            if let m = yamlCommentRx.firstMatch(in: line, range: lineNS) {
                writer.addAttribute(.foregroundColor, value: Theme.yamlComment,
                    range: NSRange(location: lineRange.location + m.range.location, length: m.range.length))
            }
        }
    }

    private static func inline(_ regex: NSRegularExpression, _ writer: AttributeWriter,
                               _ text: String, _ range: NSRange, _ excluded: [NSRange],
                               _ attrs: [NSAttributedString.Key: Any]) {
        regex.enumerateMatches(in: text, options: .withTransparentBounds, range: range) { m, _, _ in
            guard let m, !CodeRanges.overlaps(m.range, excluded) else { return }
            let whole = m.range
            let content = m.numberOfRanges > 1 ? m.range(at: 1) : whole
            guard content.location != NSNotFound else { return }
            writer.addAttributes(attrs, range: content)
            let leading = NSRange(location: whole.location, length: content.location - whole.location)
            let tStart = content.location + content.length
            let trailing = NSRange(location: tStart, length: whole.location + whole.length - tStart)
            if leading.length > 0 { writer.mark(leading) }
            if trailing.length > 0 { writer.mark(trailing) }
        }
    }

    private struct AttributeWriter {
        let storage: NSTextStorage
        let range: NSRange
        let cursorLine: NSRange
        let bodyColor: NSColor

        func addAttribute(_ key: NSAttributedString.Key, value: Any, range: NSRange) {
            addAttributes([key: value], range: range)
        }

        func addAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
            let clipped = NSIntersectionRange(range, self.range)
            if clipped.length > 0 { storage.addAttributes(attributes, range: clipped) }
        }

        func mark(_ range: NSRange) {
            let revealed = NSIntersectionRange(range, cursorLine).length > 0
                || NSLocationInRange(range.location, cursorLine)
            addAttribute(.foregroundColor, value: revealed ? bodyColor : Theme.marker, range: range)
        }
    }
}
