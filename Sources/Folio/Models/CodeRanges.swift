import Foundation

/// Code delimiters and their contents, in source order. UTF-16 offsets let
/// callers compare these directly with Foundation's regex match ranges.
enum CodeRanges {
    static func inMarkdown(_ text: String) -> [NSRange] {
        let source = text as NSString
        var ranges: [NSRange] = []
        var proseStart = 0
        var lineStart = 0
        var openFence: (start: Int, marker: unichar, count: Int, quoteDepth: Int)?

        while lineStart < source.length {
            var lineEnd = 0, contentsEnd = 0
            source.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                                for: NSRange(location: lineStart, length: 0))
            // Quote markers are part of the container, not the code. Inside
            // a fence, any extra quote markers belong to the literal text.
            var line = contentStart(in: source, start: lineStart, end: contentsEnd,
                                    maxQuotes: openFence?.quoteDepth ?? .max)
            if let open = openFence, line.quotes < open.quoteDepth {
                ranges.append(NSRange(location: open.start, length: lineStart - open.start))
                openFence = nil
                proseStart = lineStart
                line = contentStart(in: source, start: lineStart, end: contentsEnd, maxQuotes: .max)
            }
            if let fence = fence(in: source, start: line.index, end: contentsEnd) {
                if let open = openFence {
                    if fence.marker == open.marker, fence.count >= open.count, fence.blankTail {
                        ranges.append(NSRange(location: open.start, length: lineEnd - open.start))
                        openFence = nil
                        proseStart = lineEnd
                    }
                } else if fence.canOpen {
                    appendSpans(in: source, start: proseStart, end: lineStart, to: &ranges)
                    openFence = (lineStart, fence.marker, fence.count, line.quotes)
                }
            } else if openFence == nil, line.index == contentsEnd {
                appendSpans(in: source, start: proseStart, end: lineStart, to: &ranges)
                proseStart = lineEnd
            }
            lineStart = lineEnd
        }
        if let open = openFence {
            ranges.append(NSRange(location: open.start, length: source.length - open.start))
        } else {
            appendSpans(in: source, start: proseStart, end: source.length, to: &ranges)
        }
        return ranges
    }

    private static func contentStart(in source: NSString, start: Int, end: Int, maxQuotes: Int)
        -> (index: Int, quotes: Int) {
        var index = start
        var quotes = 0
        while index < end {
            let char = source.character(at: index)
            if char == 62, quotes < maxQuotes { quotes += 1 }   // block quote prefix
            else if !isHorizontalSpace(char) { break }
            index += 1
        }
        return (index, quotes)
    }

    private static func fence(in source: NSString, start: Int, end: Int)
        -> (marker: unichar, count: Int, blankTail: Bool, canOpen: Bool)? {
        guard start < end else { return nil }
        // Folio also displays indented fences, such as those under list items, as code.
        var i = start
        let marker = source.character(at: i)
        guard marker == 96 || marker == 126 else { return nil }   // backtick or tilde
        let runStart = i
        while i < end, source.character(at: i) == marker { i += 1 }
        let count = i - runStart
        guard count >= 3 else { return nil }
        let tail = i..<end
        return (marker, count, tail.allSatisfy { isHorizontalSpace(source.character(at: $0)) },
                marker != 96 || !tail.contains { source.character(at: $0) == 96 })
    }

    private static func isHorizontalSpace(_ char: unichar) -> Bool {
        char == 32 || char == 9
    }

    private static func appendSpans(in source: NSString, start: Int, end: Int, to ranges: inout [NSRange]) {
        var runs: [(start: Int, end: Int, escaped: Bool)] = []
        var i = start
        var backslashes = 0
        while i < end {
            let char = source.character(at: i)
            if char == 96 {
                let runStart = i
                repeat { i += 1 } while i < end && source.character(at: i) == 96
                runs.append((runStart, i, backslashes % 2 == 1))
                backslashes = 0
            } else {
                backslashes = char == 92 ? backslashes + 1 : 0
                i += 1
            }
        }

        // A reverse pass finds the next exact-length closer in linear time.
        // Escapes can consume an opening backtick, but inside a span they're literal.
        var nextByLength: [Int: Int] = [:]
        var closers = Array<Int?>(repeating: nil, count: runs.count)
        for index in runs.indices.reversed() {
            let run = runs[index]
            let count = run.end - run.start
            closers[index] = nextByLength[count - (run.escaped ? 1 : 0)]
            nextByLength[count] = index
        }
        var index = 0
        while index < runs.count {
            if let closer = closers[index] {
                let run = runs[index]
                let start = run.start + (run.escaped ? 1 : 0)
                ranges.append(NSRange(location: start, length: runs[closer].end - start))
                index = closer + 1
            } else {
                index += 1
            }
        }
    }
}
