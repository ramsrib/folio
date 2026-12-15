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

    /// - Parameter theme: fonts/metrics for the user's current body size and
    ///   reading font, so writing mode matches reading mode.
    /// - Parameter resolveWikilink: returns true if the target note exists.
    static func apply(to storage: NSTextStorage, theme: Theme, cursorLine: NSRange,
                      resolveWikilink: (String) -> Bool) {
        let text = storage.string
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)

        storage.beginEditing()
        defer { storage.endEditing() }

        storage.setAttributes(theme.baseAttributes, range: full)

        // Frontmatter is YAML, not Markdown: style it as metadata (mono, dimmed,
        // keys tinted) and — critically — exclude it from every Markdown rule
        // below. A YAML comment (`# deploy notes`) once rendered as a giant H1.
        let syntax = MarkdownParser.syntaxRanges(in: text)
        if let fm = syntax.frontmatter { styleFrontmatter(storage, ns, fm, theme, cursorLine) }
        let content: NSRange = syntax.frontmatter.map {
            NSRange(location: NSMaxRange($0), length: ns.length - NSMaxRange($0))
        } ?? full
        let excluded = syntax.excluded
        let blockCode = syntax.blockCode
        let nonProse = (blockCode + syntax.ignored).sorted { $0.location < $1.location }

        ns.enumerateSubstrings(in: content, options: .byLines) { sub, lineRange, _, _ in
            guard !InlineMarkdown.overlaps(lineRange, blockCode) else { return }
            let line = sub ?? ns.substring(with: lineRange)
            let lineNS = NSRange(location: 0, length: (line as NSString).length)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let m = heading.firstMatch(in: line, range: lineNS) {
                let level = m.range(at: 1).length
                storage.addAttribute(.font, value: theme.heading(level), range: lineRange)
                mark(storage, NSRange(location: lineRange.location, length: min(level + 1, lineRange.length)), cursorLine, theme.text)
            } else if let m = task.firstMatch(in: line, range: lineNS) {
                let g1 = m.range(at: 1), g2 = m.range(at: 2), g3 = m.range(at: 3)
                mark(storage, NSRange(location: lineRange.location, length: g1.length + g2.length), cursorLine, theme.text)
                let checked = ns.substring(
                    with: NSRange(location: lineRange.location + g2.location + 1, length: 1)).lowercased() == "x"
                if checked {
                    storage.addAttribute(.foregroundColor, value: Theme.accent,
                        range: NSRange(location: lineRange.location + g2.location, length: g2.length))
                    if g3.length > 0 {
                        storage.addAttributes(
                            [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: Theme.marker],
                            range: NSRange(location: lineRange.location + g3.location, length: g3.length))
                    }
                }
            } else if trimmed.hasPrefix(">") {
                storage.addAttribute(.foregroundColor, value: theme.secondary, range: lineRange)
            } else if let m = unordered.firstMatch(in: line, range: lineNS) {
                let r = m.range(at: 1)
                mark(storage, NSRange(location: lineRange.location + r.location, length: r.length), cursorLine, theme.text)
            } else if let m = ordered.firstMatch(in: line, range: lineNS) {
                let r = m.range(at: 1)
                storage.addAttribute(.foregroundColor, value: Theme.accent,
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
            inline(regex, storage, text, content, excluded, cursorLine, attributes, theme.text)
        }
        for span in syntax.inlineCode {
            storage.addAttributes([.font: theme.mono, .backgroundColor: Theme.codeBg], range: span.body)
            mark(storage, NSRange(location: span.whole.location, length: span.body.location - span.whole.location),
                 cursorLine, theme.text)
            mark(storage, NSRange(location: NSMaxRange(span.body), length: NSMaxRange(span.whole) - NSMaxRange(span.body)),
                 cursorLine, theme.text)
        }

        // Wikilinks: resolved (accent) vs unresolved (red); whole span clickable.
        wiki.enumerateMatches(in: text, range: content) { m, _, _ in
            guard let m, !InlineMarkdown.overlaps(m.range, excluded) else { return }
            let whole = m.range, content = m.range(at: 1)
            let link = InlineMarkdown.Wikilink(ns.substring(with: content))
            let resolved = (link.target.isEmpty && link.heading != nil) || resolveWikilink(link.target)
            storage.addAttribute(.foregroundColor, value: resolved ? Theme.accent : Theme.unresolved, range: content)
            if let url = link.url { storage.addAttribute(.link, value: url, range: whole) }
            mark(storage, NSRange(location: whole.location, length: 2), cursorLine, theme.text)              // [[
            mark(storage, NSRange(location: NSMaxRange(whole) - 2, length: 2), cursorLine, theme.text)       // ]]
        }

        // Markdown links: text styled + clickable, brackets/url dimmed.
        mdLink.enumerateMatches(in: text, range: content) { m, _, _ in
            guard let m else { return }
            let whole = m.range, label = m.range(at: 1), dest = m.range(at: 2)
            let opening = NSRange(location: whole.location, length: label.location - whole.location)
            let trailing = NSRange(location: NSMaxRange(label), length: NSMaxRange(whole) - NSMaxRange(label))
            guard !InlineMarkdown.overlaps(whole, nonProse),
                  !InlineMarkdown.overlaps(opening, excluded),
                  !InlineMarkdown.overlaps(trailing, excluded) else { return }
            storage.addAttributes([.foregroundColor: Theme.accent,
                                   .underlineStyle: NSUnderlineStyle.single.rawValue], range: label)
            if let url = URL(string: ns.substring(with: dest)) { storage.addAttribute(.link, value: url, range: label) }
            mark(storage, opening, cursorLine, theme.text)
            mark(storage, trailing, cursorLine, theme.text)
        }

        tag.enumerateMatches(in: text, range: content) { m, _, _ in
            guard let m, !InlineMarkdown.overlaps(m.range, excluded) else { return }
            storage.addAttribute(.foregroundColor, value: Theme.accent, range: m.range)
        }

        for r in blockCode { storage.addAttributes([.font: theme.mono, .backgroundColor: Theme.codeBg], range: r) }
    }

    // MARK: Frontmatter

    private static let yamlKey = rx("^\\s*(-\\s+)?[A-Za-z0-9_.-]+(?=:)")
    private static let yamlCommentRx = rx("(^|\\s)#[^\\n]*")

    /// Metadata styling: mono + dimmed base, keys tinted, YAML comments dimmest,
    /// and the `---` fences on the marker/reveal treatment like other syntax.
    private static func styleFrontmatter(_ storage: NSTextStorage, _ ns: NSString,
                                         _ fm: NSRange, _ theme: Theme, _ cursorLine: NSRange) {
        storage.addAttributes([.font: theme.mono, .foregroundColor: theme.secondary], range: fm)
        ns.enumerateSubstrings(in: fm, options: .byLines) { sub, lineRange, _, _ in
            let line = sub ?? ns.substring(with: lineRange)
            let lineNS = NSRange(location: 0, length: (line as NSString).length)
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                mark(storage, lineRange, cursorLine, theme.text)   // fences dim, reveal on cursor
                return
            }
            if let m = yamlKey.firstMatch(in: line, range: lineNS) {
                storage.addAttribute(.foregroundColor, value: Theme.accent,
                    range: NSRange(location: lineRange.location + m.range.location, length: m.range.length))
            }
            if let m = yamlCommentRx.firstMatch(in: line, range: lineNS) {
                storage.addAttribute(.foregroundColor, value: Theme.yamlComment,
                    range: NSRange(location: lineRange.location + m.range.location, length: m.range.length))
            }
        }
    }

    private static func inline(_ regex: NSRegularExpression, _ storage: NSTextStorage,
                               _ text: String, _ full: NSRange, _ excluded: [NSRange], _ cursorLine: NSRange,
                               _ attrs: [NSAttributedString.Key: Any], _ bodyColor: NSColor) {
        regex.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m, !InlineMarkdown.overlaps(m.range, excluded) else { return }
            let whole = m.range
            let content = m.numberOfRanges > 1 ? m.range(at: 1) : whole
            guard content.location != NSNotFound else { return }
            storage.addAttributes(attrs, range: content)
            let leading = NSRange(location: whole.location, length: content.location - whole.location)
            let tStart = content.location + content.length
            let trailing = NSRange(location: tStart, length: whole.location + whole.length - tStart)
            if leading.length > 0 { mark(storage, leading, cursorLine, bodyColor) }
            if trailing.length > 0 { mark(storage, trailing, cursorLine, bodyColor) }
        }
    }

    private static func mark(_ storage: NSTextStorage, _ range: NSRange, _ cursorLine: NSRange,
                             _ bodyColor: NSColor) {
        let revealed = NSIntersectionRange(range, cursorLine).length > 0
            || NSLocationInRange(range.location, cursorLine)
        storage.addAttribute(.foregroundColor, value: revealed ? bodyColor : Theme.marker, range: range)
    }
}
