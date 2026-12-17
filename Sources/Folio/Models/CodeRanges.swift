import Foundation
import Markdown

/// Locates frontmatter, fenced/indented code blocks, HTML blocks, and inline
/// code spans as UTF-16 `NSRange`s in raw Markdown source so tag and link
/// indexers never match inside code or YAML.
struct CodeRanges {
    let frontmatter: NSRange?
    let blockRanges: [NSRange]
    let ignored: [NSRange]
    let inlineCode: [CodeSpan]
    let nonProse: [NSRange]
    let code: [NSRange]
    let excluded: [NSRange]

    private static let blankLine = try! NSRegularExpression(pattern: #"\r?\n[ \t]*(?=\r?\n)"#)

    init(_ text: String) {
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)

        let body: String
        let bodyCharOffset: Int
        if let parts = Frontmatter.split(text) {
            frontmatter = NSRange(location: 0, length: parts.bodyCharOffset)
            body = parts.body
            bodyCharOffset = parts.bodyCharOffset
        } else {
            frontmatter = nil
            body = text
            bodyCharOffset = 0
        }

        // Map 1-based line + 1-based UTF-8 column from swift-markdown AST to UTF-16 offsets.
        let lines = Self.lineTable(in: body, baseUTF16: bodyCharOffset)
        var walker = BlockCollector(lines: lines)
        walker.visit(Document(parsing: body))
        blockRanges = walker.codeBlocks.sorted { $0.location < $1.location }
        ignored = walker.htmlBlocks.sorted { $0.location < $1.location }

        nonProse = (blockRanges + ignored + [frontmatter].compactMap { $0 }).sorted { $0.location < $1.location }
        let blankLines = Self.blankLine.matches(in: text, range: full).map(\.range)

        var spans: [CodeSpan] = []
        var start = 0
        for boundary in (nonProse + blankLines).sorted(by: { $0.location < $1.location }) {
            if boundary.location > start {
                spans += Self.codeSpans(in: source,
                    range: NSRange(location: start, length: boundary.location - start))
            }
            start = max(start, boundary.upperBound)
        }
        spans += Self.codeSpans(in: source, range: NSRange(location: start, length: source.length - start))
        inlineCode = spans
        let spanRanges = spans.map(\.whole)
        code = (blockRanges + spanRanges).sorted { $0.location < $1.location }
        excluded = (nonProse + spanRanges).sorted { $0.location < $1.location }
    }

    static func inMarkdown(_ text: String) -> [NSRange] {
        CodeRanges(text).code
    }

    static func overlaps(_ range: NSRange, _ sorted: [NSRange]) -> Bool {
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(sorted[mid]) <= range.location { lo = mid + 1 }
            else { hi = mid }
        }
        return lo < sorted.count && sorted[lo].location < NSMaxRange(range)
    }

    struct CodeSpan: Hashable {
        let whole: NSRange
        let body: NSRange
    }

    /// An opener pairs with the next backtick run of the same length. Escapes
    /// can quote an opening backtick, while backslashes inside code are literal.
    static func codeSpans(in ns: NSString, range: NSRange) -> [CodeSpan] {
        guard range.length >= 3, ns.range(of: "`", options: .literal, range: range).location != NSNotFound
        else { return [] }
        let end = NSMaxRange(range)
        var runs: [NSRange] = []
        var escaped: [Bool] = []
        var i = range.location
        var slashCount = 0
        while i < end {
            let character = ns.character(at: i)
            if character == 96 {
                let start = i
                repeat { i += 1 } while i < end && ns.character(at: i) == 96
                runs.append(NSRange(location: start, length: i - start))
                escaped.append(slashCount % 2 == 1)
            } else {
                i += 1
            }
            slashCount = character == 92 ? slashCount + 1 : 0
        }

        var nextByLength: [Int: Int] = [:]
        var closers = [Int?](repeating: nil, count: runs.count)
        for index in runs.indices.reversed() {
            let length = runs[index].length
            let openingLength = length - (escaped[index] ? 1 : 0)
            if openingLength > 0 { closers[index] = nextByLength[openingLength] }
            nextByLength[length] = index
        }

        var spans: [CodeSpan] = []
        var index = 0
        while index < runs.count {
            guard let closer = closers[index] else { index += 1; continue }
            let first = runs[index]
            let last = runs[closer]
            let start = first.location + (escaped[index] ? 1 : 0)
            spans.append(CodeSpan(
                whole: NSRange(location: start, length: NSMaxRange(last) - start),
                body: NSRange(location: NSMaxRange(first), length: last.location - NSMaxRange(first))))
            index = closer + 1
        }
        return spans
    }

    // MARK: - AST SourceRange → UTF-16 NSRange

    private struct LineEntry {
        let utf16Start: Int
        let utf16LineEnd: Int   // including trailing newline
        let trimmedPrefix: Character?
    }

    private static func lineTable(in body: String, baseUTF16: Int) -> [LineEntry] {
        var entries: [LineEntry] = []
        let ns = body as NSString
        var pos = 0
        while pos < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: pos, length: 0))
            let text = ns.substring(with: lineRange)
            let first = text.first(where: { $0 != " " && $0 != "\t" })
            entries.append(LineEntry(utf16Start: baseUTF16 + lineRange.location,
                                     utf16LineEnd: baseUTF16 + NSMaxRange(lineRange),
                                     trimmedPrefix: first))
            if NSMaxRange(lineRange) <= pos { break }
            pos = NSMaxRange(lineRange)
        }
        return entries
    }

    private struct BlockCollector: MarkupWalker {
        let lines: [LineEntry]
        var codeBlocks: [NSRange] = []
        var htmlBlocks: [NSRange] = []

        private func range(for node: Markup) -> NSRange? {
            guard let r = node.range else { return nil }
            let startIdx = r.lowerBound.line - 1
            var endIdx = (r.upperBound.column == 0 ? r.upperBound.line - 1 : r.upperBound.line) - 1
            // cmark-gfm can report end_line on the following line when an unclosed
            // fenced block ends at a blockquote boundary; trim non-quoted trailing lines.
            if node.parent is BlockQuote {
                while endIdx > startIdx, lines.indices.contains(endIdx), lines[endIdx].trimmedPrefix != ">" {
                    endIdx -= 1
                }
            }
            guard lines.indices.contains(startIdx), lines.indices.contains(endIdx),
                  endIdx >= startIdx else { return nil }
            let start = lines[startIdx].utf16Start
            let end = lines[endIdx].utf16LineEnd
            return NSRange(location: start, length: max(0, end - start))
        }

        mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
            if let r = range(for: codeBlock) { codeBlocks.append(r) }
        }

        mutating func visitHTMLBlock(_ html: HTMLBlock) {
            if let r = range(for: html) { htmlBlocks.append(r) }
        }
    }
}
