import Foundation

/// The code delimiters and their contents, using UTF-16 offsets in the source.
/// The block parser supplies container and prose boundaries so every document
/// consumer makes the same decision about what the delimiters belong to.
struct CodeRanges {
    struct Fence {
        let marker: Character
        let count: Int
        let indent: Int
        let info: String

        /// The parser removes the enclosing quote and list prefixes first.
        init?(_ line: String) {
            let source = line as NSString
            var start = 0
            while start < source.length, source.character(at: start) == 32 { start += 1 }
            guard start <= 3, start < source.length else { return nil }
            let character = source.character(at: start)
            guard character == 96 || character == 126 else { return nil }
            var end = start + 1
            while end < source.length, source.character(at: end) == character { end += 1 }
            guard end - start >= 3 else { return nil }
            marker = character == 96 ? "`" : "~"
            count = end - start
            indent = start
            info = source.substring(from: end).trimmingCharacters(in: Self.horizontalSpace)
        }

        private static let horizontalSpace = CharacterSet(charactersIn: " \t")

        var canOpen: Bool { marker != "`" || !info.utf8.contains(96) }

        func closes(_ opener: Fence) -> Bool {
            marker == opener.marker && count >= opener.count && info.isEmpty
        }
    }

    struct FencedBlock {
        struct Closing {
            let range: NSRange
            let count: Int
        }

        let delimiter: Fence
        let opening: NSRange
        let closing: Closing?
    }

    struct BlockCode {
        let range: NSRange
        var fence: FencedBlock?
    }

    struct Boundaries {
        var frontmatter: NSRange?
        var blocks: [BlockCode] = []
        var ignored: [NSRange] = []
        var inlineEdges: [Int] = []
    }

    let frontmatter: NSRange?
    let blocks: [BlockCode]
    let ignored: [NSRange]
    let inlineCode: [CodeSpan]
    let blockRanges: [NSRange]
    let nonProse: [NSRange]
    let code: [NSRange]
    let excluded: [NSRange]

    private static let blankLine = try! NSRegularExpression(pattern: #"\r?\n[ \t]*(?=\r?\n)"#)

    init(_ text: String) {
        let boundaries = MarkdownParser.sourceBoundaries(in: text)
        frontmatter = boundaries.frontmatter
        blocks = boundaries.blocks
        ignored = boundaries.ignored
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        blockRanges = blocks.map(\.range)
        nonProse = (blockRanges + ignored + [frontmatter].compactMap { $0 }).sorted { $0.location < $1.location }
        let blankLines = Self.blankLine.matches(in: text, range: full).map(\.range)
        let edges = boundaries.inlineEdges.map { NSRange(location: $0, length: 0) }
        var spans: [CodeSpan] = []
        var start = 0
        // An inline opener cannot reach across a blank line or block boundary.
        for boundary in (nonProse + blankLines + edges).sorted(by: { $0.location < $1.location }) {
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

    /// Ranges from the scanner are ordered and disjoint.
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

        // Find the next matching run in one pass, even when most runs are
        // unmatched. An escaped opener leaves the rest of its run available.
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
}
