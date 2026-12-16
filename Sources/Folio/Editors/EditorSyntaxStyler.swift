import AppKit

/// Restyles edited paragraphs and the old and new caret lines. The document's
/// source ranges are cached so caret moves can reuse the same Markdown context.
@MainActor
final class EditorSyntaxStyler {
    private var context: CodeRanges?
    private var cursorLine: NSRange?
    private var dirty: NSRange?
    private var needsFullPass = true

    var hasPendingEdit: Bool { needsFullPass || dirty != nil }

    /// AppKit's range describes the replacement in the resulting string.
    func recordEdit(in text: NSString, range: NSRange, delta: Int) {
        guard !needsFullPass, let context else {
            self.context = nil
            return
        }
        let current = CodeRanges(text as String)
        self.context = current
        func moved(_ previous: NSRange) -> NSRange { shifted(previous, across: range, delta: delta) }
        guard Self.sameDelimiters(context, current, moved: moved) else {
            needsFullPass = true
            return
        }

        var refresh = Self.lines(in: text, covering: range, includeEndpoint: true)
        if let pending = dirty { refresh = NSUnionRange(refresh, moved(pending)) }

        // Pairing a backtick can change a span several lines from the edit.
        // Refresh both the old and new extents of affected syntax.
        let oldSpans = Set(context.inlineCode.map {
            CodeRanges.CodeSpan(whole: moved($0.whole), body: moved($0.body))
        })
        let newSpans = Set(current.inlineCode)
        for span in oldSpans.symmetricDifference(newSpans) {
            refresh = NSUnionRange(refresh, span.whole)
        }
        let oldRegions = Set((context.blockRanges + context.ignored).map(moved))
        let newRegions = Set(current.blockRanges + current.ignored)
        for region in oldRegions.symmetricDifference(newRegions) {
            refresh = NSUnionRange(refresh, region)
        }

        dirty = MarkdownHighlighter.matchingLines(in: text, covering: Self.lines(in: text, covering: refresh))
        if let previous = cursorLine { cursorLine = moved(previous) }
    }

    private static func sameDelimiters(_ before: CodeRanges, _ after: CodeRanges,
                                       moved: (NSRange) -> NSRange) -> Bool {
        guard before.frontmatter.map(moved) == after.frontmatter else { return false }
        let oldFences = before.blocks.compactMap(\.fence)
        let newFences = after.blocks.compactMap(\.fence)
        guard oldFences.count == newFences.count else { return false }
        return zip(oldFences, newFences).allSatisfy { old, new in
            old.delimiter.marker == new.delimiter.marker && old.delimiter.count == new.delimiter.count
                && moved(old.opening) == new.opening
                && old.closing.map { moved($0.range) } == new.closing?.range
                && old.closing?.count == new.closing?.count
        }
    }

    func apply(to storage: NSTextStorage, theme: Theme, caret: Int, full: Bool = false,
               resolveWikilink: (String) -> Bool) {
        let text = storage.string as NSString
        let line = Self.lines(in: text, covering: NSRange(location: min(caret, text.length), length: 0))
        let previous = cursorLine
        guard full || hasPendingEdit || line != previous else { return }
        cursorLine = line
        storage.beginEditing()
        defer { storage.endEditing() }

        let context = (full ? nil : self.context) ?? CodeRanges(storage.string)
        self.context = context
        if full || needsFullPass {
            style(storage, in: NSRange(location: 0, length: text.length), context: context,
                  theme: theme, cursor: line, resolveWikilink: resolveWikilink)
        } else {
            let ranges = [line, dirty, previous].compactMap { $0 }.filter { $0.length > 0 }
            let paragraphs = ranges.map { text.paragraphRange(for: $0) }
            var merged: [NSRange] = []
            for range in paragraphs.sorted(by: { $0.location < $1.location }) {
                if let last = merged.last, range.location <= NSMaxRange(last) {
                    merged[merged.count - 1] = NSUnionRange(last, range)
                } else {
                    merged.append(range)
                }
            }
            for range in merged {
                style(storage, in: range, context: context, theme: theme, cursor: line,
                      resolveWikilink: resolveWikilink)
            }
        }
        dirty = nil
        needsFullPass = false
    }

    private func style(_ storage: NSTextStorage, in range: NSRange, context: CodeRanges,
                       theme: Theme, cursor: NSRange, resolveWikilink: (String) -> Bool) {
        MarkdownHighlighter.apply(to: storage, in: range, context: context, theme: theme, cursorLine: cursor,
                                  resolveWikilink: resolveWikilink)
        applyHeadingMetrics(storage, in: range, context: context, theme: theme)
    }

    private func applyHeadingMetrics(_ storage: NSTextStorage, in range: NSRange, context: CodeRanges, theme: Theme) {
        let text = storage.string as NSString
        text.enumerateSubstrings(in: range, options: .byLines) { value, line, enclosing, _ in
            guard !CodeRanges.overlaps(line, context.blockRanges),
                  context.frontmatter.map({ NSLocationInRange(line.location, $0) }) != true else { return }
            guard let value, value.hasPrefix("#") else { return }
            let hashes = value.prefix { $0 == "#" }
            guard (1...6).contains(hashes.count), value.dropFirst(hashes.count).first?.isWhitespace == true else { return }
            let level = hashes.count
            let heading = theme.heading(level)
            storage.enumerateAttribute(.font, in: line) { value, run, _ in
                let font: NSFont
                switch value as? NSFont {
                case theme.bold: font = NSFontManager.shared.convert(heading, toHaveTrait: .boldFontMask)
                case theme.italic: font = NSFontManager.shared.convert(heading, toHaveTrait: .italicFontMask)
                case theme.mono:
                    font = .monospacedSystemFont(ofSize: heading.pointSize * Typography.inlineCode, weight: .regular)
                default: font = heading
                }
                storage.addAttribute(.font, value: font, range: run)
            }
            let paragraph = theme.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            paragraph.lineSpacing = Typography.headingLeading(level, body: theme.bodySize)
            storage.addAttributes([.kern: Typography.tracking(forSize: heading.pointSize), .paragraphStyle: paragraph],
                                  range: enclosing)
        }
    }

    private func shifted(_ previous: NSRange, across edit: NSRange, delta: Int) -> NSRange {
        let oldEnd = edit.upperBound - delta
        if previous.upperBound <= edit.location { return previous }
        if previous.location >= oldEnd {
            return NSRange(location: previous.location + delta, length: previous.length)
        }
        let start = min(previous.location, edit.location)
        let end = previous.upperBound >= oldEnd ? previous.upperBound + delta : edit.upperBound
        return NSRange(location: start, length: end - start)
    }

    private static func lines(in text: NSString, covering range: NSRange, includeEndpoint: Bool = false) -> NSRange {
        let first = text.lineRange(for: NSRange(location: min(range.location, text.length), length: 0))
        let end = includeEndpoint || range.length == 0 ? range.upperBound : range.upperBound - 1
        let last = text.lineRange(for: NSRange(location: min(end, text.length), length: 0))
        return NSUnionRange(first, last)
    }
}
