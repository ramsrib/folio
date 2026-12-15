import AppKit

/// The highlighter takes a complete buffer. Give it only the affected paragraphs,
/// with enough surrounding syntax to classify lines inside a fence or frontmatter.
@MainActor
final class EditorSyntaxStyler {
    private enum DelimiterKind: Equatable {
        case frontmatterOpening, frontmatter, fence(Int)
    }

    private struct Delimiter {
        let kind: DelimiterKind
        var line: NSRange
    }

    private enum RegionKind { case frontmatter, fence }

    private struct Region {
        let kind: RegionKind
        let opening: NSRange
        let closing: NSRange?
        let range: NSRange
    }

    private static let backtick: Character = "\u{60}"
    private static let fence = String(repeating: "\u{60}", count: 3)
    private var delimiters: [Delimiter] = []
    private var regions: [Region] = []
    private var cursorLine: NSRange?
    private var dirty: NSRange?
    private var needsFullPass = true

    var hasPendingEdit: Bool { needsFullPass || dirty != nil }

    /// AppKit reports the edited range in the resulting string, with the
    /// original length available from the delta. Keep delimiter offsets in that
    /// same coordinate system so ordinary typing only inspects the edited lines.
    func recordEdit(in text: NSString, range: NSRange, delta: Int) {
        guard !needsFullPass else { return }
        let changed = Self.lines(in: text, covering: range, includeEndpoint: true)
        let oldEnd = NSMaxRange(changed) - delta
        let replaced = delimiters.filter { $0.line.location >= changed.location && $0.line.location < oldEnd }
        let current = Self.scan(text, in: changed)
        guard replaced.map(\.kind) == current.map(\.kind) else {
            needsFullPass = true
            return
        }

        let before = delimiters.prefix { $0.line.location < changed.location }
        let after = delimiters.drop(while: { $0.line.location < oldEnd }).map {
            Delimiter(kind: $0.kind, line: NSRange(location: $0.line.location + delta, length: $0.line.length))
        }
        delimiters = Array(before) + current + after
        regions = Self.regions(in: text, delimiters: delimiters)

        // A change to a fence's info string can affect everything it contains.
        // Other edits in a code block only need the affected lines.
        var refresh = changed
        for region in regions where region.kind == .fence {
            if NSIntersectionRange(region.opening, changed).length > 0
                || region.closing.map({ NSIntersectionRange($0, changed).length > 0 }) == true {
                refresh = NSUnionRange(refresh, region.range)
            }
        }

        if let pending = dirty { refresh = NSUnionRange(refresh, shifted(pending, across: range, delta: delta)) }
        dirty = Self.lines(in: text, covering: refresh)
        if let previous = cursorLine { cursorLine = shifted(previous, across: range, delta: delta) }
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

        if full || needsFullPass {
            let whole = NSRange(location: 0, length: text.length)
            delimiters = Self.scan(text, in: whole)
            regions = Self.regions(in: text, delimiters: delimiters)
            MarkdownHighlighter.apply(to: storage, theme: theme, cursorLine: line,
                                      resolveWikilink: resolveWikilink)
            applyHeadingMetrics(storage, in: whole, theme: theme)
        } else {
            var ranges = [dirty].compactMap { $0 }
            if line != previous || dirty != nil {
                ranges.append(line)
                if let previous { ranges.append(Self.lines(in: text, covering: previous)) }
            }
            var merged: [NSRange] = []
            for range in ranges.sorted(by: { $0.location < $1.location }) where range.length > 0 {
                if let last = merged.last, range.location <= NSMaxRange(last) {
                    merged[merged.count - 1] = NSUnionRange(last, range)
                } else {
                    merged.append(range)
                }
            }
            for range in merged {
                applySlice(to: storage, text: text, range: range, theme: theme, cursor: line,
                           resolveWikilink: resolveWikilink)
            }
        }
        dirty = nil
        needsFullPass = false
    }

    private func applySlice(to storage: NSTextStorage, text: NSString, range: NSRange,
                            theme: Theme, cursor: NSRange, resolveWikilink: (String) -> Bool) {
        // Split at region boundaries so adding synthetic delimiters cannot
        // change how an adjacent Markdown paragraph is classified.
        var start = range.location
        for region in regions where NSIntersectionRange(region.range, range).length > 0 {
            let intersection = NSIntersectionRange(region.range, range)
            if start < intersection.location {
                styleSlice(to: storage, text: text,
                           range: NSRange(location: start, length: intersection.location - start),
                           theme: theme, cursor: cursor, region: nil, resolveWikilink: resolveWikilink)
            }
            styleSlice(to: storage, text: text, range: intersection, theme: theme, cursor: cursor,
                       region: region, resolveWikilink: resolveWikilink)
            start = NSMaxRange(intersection)
        }
        if start < NSMaxRange(range) {
            styleSlice(to: storage, text: text, range: NSRange(location: start, length: NSMaxRange(range) - start),
                       theme: theme, cursor: cursor, region: nil, resolveWikilink: resolveWikilink)
        }
        applyHeadingMetrics(storage, in: range, theme: theme)
    }

    private func styleSlice(to storage: NSTextStorage, text: NSString, range: NSRange,
                            theme: Theme, cursor: NSRange, region: Region?, resolveWikilink: (String) -> Bool) {
        var prefix = "\n"   // A slice starting with a horizontal rule is not frontmatter.
        var suffix = ""
        if let region {
            let includesOpening = range.location == region.opening.location
            switch region.kind {
            case .frontmatter:
                prefix = includesOpening ? "" : "---\n"
                if range.upperBound != region.range.upperBound { suffix = "\n---" }
            case .fence:
                prefix = includesOpening ? "" : Self.fence + "\n"
            }
        }

        let body = text.substring(with: range)
        let scratch = NSTextStorage(string: prefix + body + suffix)
        let inset = (prefix as NSString).length
        let scratchRange = NSRange(location: inset, length: range.length)
        let intersection = NSIntersectionRange(range, cursor)
        let caret = intersection.length == 0 ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: intersection.location - range.location + inset, length: intersection.length)
        MarkdownHighlighter.apply(to: scratch, theme: theme, cursorLine: caret,
                                  resolveWikilink: resolveWikilink)
        scratch.enumerateAttributes(in: scratchRange) { attrs, source, _ in
            storage.setAttributes(attrs, range: NSRange(location: source.location - inset + range.location,
                                                        length: source.length))
        }
    }

    private func applyHeadingMetrics(_ storage: NSTextStorage, in range: NSRange, theme: Theme) {
        let text = storage.string as NSString
        var regions = regions.makeIterator()
        var region = regions.next()
        text.enumerateSubstrings(in: range, options: .byLines) { value, line, enclosing, _ in
            while let active = region, active.range.upperBound <= line.location { region = regions.next() }
            if let region, NSLocationInRange(line.location, region.range) { return }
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
        let oldEnd = NSMaxRange(edit) - delta
        func map(_ location: Int) -> Int {
            if location < edit.location { return location }
            return location >= oldEnd ? location + delta : edit.location
        }
        let start = map(previous.location)
        return NSRange(location: start, length: map(previous.upperBound) - start)
    }

    private static func lines(in text: NSString, covering range: NSRange, includeEndpoint: Bool = false) -> NSRange {
        let first = text.lineRange(for: NSRange(location: min(range.location, text.length), length: 0))
        let end = includeEndpoint || range.length == 0 ? range.upperBound : range.upperBound - 1
        let last = text.lineRange(for: NSRange(location: min(end, text.length), length: 0))
        return NSUnionRange(first, last)
    }

    private static func scan(_ text: NSString, in range: NSRange) -> [Delimiter] {
        var found: [Delimiter] = []
        text.enumerateSubstrings(in: range, options: .byLines) { value, line, enclosing, _ in
            guard let trimmed = value?.trimmingCharacters(in: .whitespaces) else { return }
            if trimmed == "---" {
                let opening = line.location == 0 && text.substring(with: enclosing) == "---\n"
                found.append(Delimiter(kind: opening ? .frontmatterOpening : .frontmatter, line: enclosing))
            } else if trimmed.hasPrefix(fence) {
                let ticks = trimmed.prefix { $0 == backtick }.count
                found.append(Delimiter(kind: .fence(ticks), line: enclosing))
            }
        }
        return found
    }

    private static func regions(in text: NSString, delimiters: [Delimiter]) -> [Region] {
        var result: [Region] = []
        var start = 0
        if let opening = delimiters.first, opening.kind == .frontmatterOpening,
           let closing = delimiters.dropFirst().first(where: { $0.kind == .frontmatter }) {
            start = closing.line.upperBound
            result.append(Region(kind: .frontmatter, opening: opening.line, closing: closing.line,
                                 range: NSRange(location: 0, length: start)))
        }

        var open: NSRange?
        for delimiter in delimiters where delimiter.line.location >= start {
            guard case .fence = delimiter.kind else { continue }
            if let opening = open {
                result.append(Region(kind: .fence, opening: opening, closing: delimiter.line,
                                     range: NSUnionRange(opening, delimiter.line)))
                open = nil
            } else {
                open = delimiter.line
            }
        }
        if let opening = open {
            result.append(Region(kind: .fence, opening: opening, closing: nil,
                                 range: NSRange(location: opening.location, length: text.length - opening.location)))
        }
        return result
    }
}
