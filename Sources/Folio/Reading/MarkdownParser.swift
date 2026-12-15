import Foundation

/// A key/value pair from a note's YAML frontmatter.
struct Prop: Identifiable, Hashable {
    let id = UUID()
    let key: String
    let value: String
}

/// A rendered block of a note. The editor still edits the literal Markdown.
struct Block: Identifiable {
    let id = UUID()
    let kind: Kind
    var quoteDepth = 0
    var listContinuationDepth: Int?
    enum Kind {
        case properties([Prop])
        case heading(level: Int, text: String, anchor: Int)
        case paragraph(text: String)
        case listItem(ordered: Bool, number: Int, indent: Int, text: String)
        case task(checked: Bool, indent: Int, text: String, checkboxIndex: Int)
        case quote(text: String)
        case callout(kind: String, title: String, body: String)
        case code(language: String, text: String)
        case divider
        case image(alt: String, source: String)
        case table(headers: [String], rows: [[String]])
    }
}

/// Line-based Markdown → [Block] parser. Deliberately forgiving: anything it
/// doesn't recognize falls through to a paragraph, so nothing is ever lost.
enum MarkdownParser {
    private static func rx(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static let headingRx = rx(##"^(#{1,6})(?:[ \t]+(.*)|$)"##)
    private static let closingHashes = rx(##"(?:^|[ \t]+)#+[ \t]*$"##)
    private static let setextRx = rx(#"^(=+|-+)[ \t]*$"#)
    private static let listRx = rx(#"^([-*+]|[0-9]{1,9}[.)])[ \t]+(.*)$"#)
    private static let taskRx = rx(#"^\[([ xX])\][ \t]*(.*)$"#)
    private static let imgWikiRx = rx(#"^!\[\[([^\]]+)\]\][ \t]*$"#)
    private static let calloutRx = rx(#"^\[!([A-Za-z]+)\][ \t]*(.*)$"#)
    private static let hrRx = rx(#"^(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
    private static let tableCellSeparator = rx(#"^:?-+:?$"#)
    private static let yamlKey = rx(#"^[^\s:#][^:]*:(?:[ \t]|$)"#)
    private static let definitionRx = rx(#"^\[([^\[\]]+)\]:[ \t]*(.+)$"#)
    private static let referenceRx = rx(#"(?<![!\[\\])\[([^\[\]\n]+)\](?:\[([^\[\]\n]*)\]|(?![\[(\]]))"#)
    private static let referenceDestinationRx = rx(#"^(<[^<>\n]*>|\S+?)(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^)]*\)))?[ \t]*$"#)
    private static let htmlBlockRx = rx(#"(?i)^</?(?:address|article|aside|blockquote|body|caption|center|col|colgroup|dd|details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|h[1-6]|head|header|hr|html|iframe|legend|li|main|menu|nav|ol|p|pre|script|section|style|summary|table|tbody|td|textarea|tfoot|th|thead|title|tr|ul)(?=[ \t/>]|$)"#)
    private static let rawHTMLRx = rx(#"(?i)^<(pre|script|style|textarea)(?=[ \t/>]|$)"#)
    private static let blankLineRx = rx(#"\r?\n[ \t]*(?=\r?\n)"#)

    /// Does this run of lines look like one paragraph wrapped at a column, rather
    /// than lines someone broke on purpose?
    ///
    /// Two signals, because either alone misreads real notes:
    ///  - **Every non-final line is long.** Wrapping fills each line to the column;
    ///    only the last comes up short. A short line in the middle was ended by
    ///    hand.
    ///  - **Continuations mostly start lowercase.** A wrap lands mid-sentence, so
    ///    the next line picks up in lowercase. Length alone can't separate
    ///    "Overall: 4/10 ⏎ Recording: https://…" (two long deliberate lines) from
    ///    wrapped prose — the capital letter can.
    static func looksHardWrapped(_ lines: [String]) -> Bool {
        guard lines.count > 1 else { return false }
        let filled = lines.dropLast().allSatisfy {
            $0.trimmingCharacters(in: .whitespaces).count >= 50
        }
        guard filled else { return false }

        let continuations = lines.dropFirst().compactMap {
            $0.trimmingCharacters(in: .whitespaces).first
        }
        guard !continuations.isEmpty else { return false }
        let lower = continuations.filter { $0.isLowercase || !$0.isLetter }.count
        return lower * 2 >= continuations.count
    }

    /// - Parameter lineBreaks: how a single newline inside a paragraph is treated.
    static func parse(_ content: String, lineBreaks: LineBreakMode = .auto) -> [Block] {
        let scan = scan(content, lineBreaks: lineBreaks)
        guard !scan.references.isEmpty else { return scan.blocks }
        return scan.blocks.map { resolveReferences(in: $0, using: scan.references) }
    }

    static func headings(in content: String) -> [(level: Int, title: String, anchor: Int)] {
        scan(content).blocks.compactMap {
            guard case let .heading(level, title, anchor) = $0.kind, !title.isEmpty else { return nil }
            return (level, title, anchor)
        }
    }

    struct SyntaxRanges {
        var frontmatter: NSRange?
        var blockCode: [NSRange] = []
        var inlineCode: [InlineMarkdown.CodeSpan] = []
        var ignored: [NSRange] = []

        var excluded: [NSRange] {
            (blockCode + inlineCode.map(\.whole) + ignored + [frontmatter].compactMap { $0 })
                .sorted { $0.location < $1.location }
        }
    }

    static func syntaxRanges(in content: String) -> SyntaxRanges {
        let document = scan(content)
        var syntax = document.syntax
        let ns = content as NSString
        var start = 0
        // A backtick in one paragraph cannot close a span across a blank line
        // or across a block whose contents are parsed as literal text.
        let blankLines = blankLineRx.matches(in: content, range: full(content)).map(\.range)
        let blockEdges = document.inlineBoundaries.map { NSRange(location: $0, length: 0) }
        for boundary in (syntax.excluded + blankLines + blockEdges).sorted(by: { $0.location < $1.location }) {
            if boundary.location > start {
                syntax.inlineCode += InlineMarkdown.codeSpans(in: ns,
                    range: NSRange(location: start, length: boundary.location - start))
            }
            start = max(start, NSMaxRange(boundary))
        }
        syntax.inlineCode += InlineMarkdown.codeSpans(in: ns,
            range: NSRange(location: start, length: ns.length - start))
        return syntax
    }

    private struct Scan {
        var blocks: [Block] = []
        var syntax = SyntaxRanges()
        var inlineBoundaries: [Int] = []
        var references: [String: String] = [:]
    }

    private struct ListItem {
        let column: Int
        var blockIndex: Int
        var lastLine: String
    }

    private struct Fence {
        let marker: Character
        let count: Int
        let indent: Int
        let info: String

        init?(_ line: String) {
            indent = indentColumns(of: line)
            guard indent <= 3 else { return nil }
            let trimmed = line.drop(while: { $0 == " " })
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            self.marker = marker
            count = trimmed.prefix(while: { $0 == marker }).count
            guard count >= 3 else { return nil }
            info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
        }

        var canOpen: Bool { marker != "`" || !info.contains("`") }

        func closes(_ opener: Fence) -> Bool {
            marker == opener.marker && count >= opener.count && info.isEmpty
        }
    }

    private static func scan(_ content: String, lineBreaks: LineBreakMode = .auto) -> Scan {
        // Keep source offsets in UTF-16, including the CR of a CRLF file.
        let rawLines = content.components(separatedBy: "\n")
        var lines: [String] = []
        var offsets: [Int] = []
        var location = 0
        for line in rawLines {
            offsets.append(location)
            lines.append(line.hasSuffix("\r") ? String(line.dropLast()) : line)
            location += (line as NSString).length + 1
        }
        if lines.last == "" { lines.removeLast() }
        let length = (content as NSString).length
        func sourceRange(from start: Int, to end: Int) -> NSRange {
            NSRange(location: offsets[start],
                    length: (end < offsets.count ? offsets[end] : length) - offsets[start])
        }

        var result = Scan()
        var paragraph: [String] = []
        var paragraphStart = 0
        var list: [ListItem] = []
        var listGap = false
        var previousQuoteDepth = 0

        func joiner(for lines: [String]) -> String {
            switch lineBreaks {
            case .preserve: return "\n"
            case .reflow: return " "
            case .auto: return looksHardWrapped(lines) ? " " : "\n"
            }
        }

        func separateInline(at line: Int) {
            result.inlineBoundaries.append(line < offsets.count ? offsets[line] : length)
        }

        func flush() {
            guard !paragraph.isEmpty else { return }
            result.blocks.append(Block(kind: .paragraph(
                text: paragraph.joined(separator: joiner(for: paragraph)))))
            paragraph.removeAll(keepingCapacity: true)
        }

        func continueList(_ text: String) {
            let index = list.count - 1
            let item = list[index]
            if item.blockIndex != result.blocks.count - 1 {
                result.blocks.append(Block(kind: .paragraph(text: text), listContinuationDepth: index))
                list[index].blockIndex = result.blocks.count - 1
            } else {
                let separator = listGap ? "\n\n" : joiner(for: [item.lastLine, text])
                let block = result.blocks[item.blockIndex]
                let kind: Block.Kind
                switch block.kind {
                case let .listItem(ordered, number, indent, existing):
                    kind = .listItem(ordered: ordered, number: number, indent: indent,
                                     text: existing + separator + text)
                case let .task(checked, indent, existing, checkboxIndex):
                    kind = .task(checked: checked, indent: indent, text: existing + separator + text,
                                 checkboxIndex: checkboxIndex)
                case let .paragraph(existing):
                    kind = .paragraph(text: existing + separator + text)
                default: return
                }
                result.blocks[item.blockIndex] = Block(kind: kind, listContinuationDepth: block.listContinuationDepth)
            }
            list[index].lastLine = text
            listGap = false
        }

        var i = 0
        if let end = frontmatterEnd(in: lines) {
            let props = parseFrontmatter(lines[1..<end])
            if !props.isEmpty { result.blocks.append(Block(kind: .properties(props))) }
            i = end + 1
            result.syntax.frontmatter = sourceRange(from: 0, to: i)
        }

        while i < lines.count {
            let line = lines[i]
            let quote = quotePrefix(line)
            let depth = quote.depth
            let unquoted = quote.text
            let trimmed = unquoted.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty && depth == 0 {
                flush(); listGap = true; i += 1; continue
            }
            if depth != previousQuoteDepth {
                list.removeAll(keepingCapacity: true)
                previousQuoteDepth = depth
            }
            let columns = indentColumns(of: unquoted)
            while let parent = list.last, columns < parent.column { list.removeLast() }
            let base = list.last?.column ?? 0
            let relative = dedent(unquoted, by: base)
            let indented = columns - base >= 4

            if let fence = Fence(relative), fence.canOpen {
                flush()
                let start = i
                var code: [String] = []
                i += 1
                while i < lines.count {
                    let next = quotePrefix(lines[i], limit: depth)
                    guard next.depth == depth else { break }
                    // A nonblank line outside the list ends the container.
                    if base > 0, indentColumns(of: next.text) < base,
                       !next.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    let body = dedent(next.text, by: base)
                    i += 1
                    if Fence(body)?.closes(fence) == true { break }
                    code.append(dedent(body, by: fence.indent))
                }
                let language = fence.info.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                result.blocks.append(Block(kind: .code(language: language, text: code.joined(separator: "\n")),
                                           quoteDepth: depth))
                result.syntax.blockCode.append(sourceRange(from: start, to: i))
                continue
            }
            if indented && paragraph.isEmpty && (list.isEmpty || listGap) {
                let start = i
                var code: [String] = []
                var lastCodeLine = i
                while i < lines.count {
                    let next = quotePrefix(lines[i], limit: depth)
                    guard next.depth == depth else { break }
                    if next.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        code.append("")
                    } else if indentColumns(of: next.text) >= base + 4 {
                        code.append(dedent(next.text, by: base + 4))
                        lastCodeLine = i
                    } else { break }
                    i += 1
                }
                i = lastCodeLine + 1
                while code.last == "" { code.removeLast() }
                result.blocks.append(Block(kind: .code(language: "", text: code.joined(separator: "\n")),
                                           quoteDepth: depth))
                result.syntax.blockCode.append(sourceRange(from: start, to: i))
                continue
            }
            if !indented, trimmed.hasPrefix("<!--") {
                flush()
                let start = i
                var commentLine = unquoted
                while !commentLine.contains("-->"), i + 1 < lines.count,
                      quotePrefix(lines[i + 1], limit: depth).depth == depth {
                    i += 1
                    commentLine = quotePrefix(lines[i], limit: depth).text
                }
                let suffix = commentLine.range(of: "-->").map { String(commentLine[$0.upperBound...]) } ?? ""
                if !suffix.trimmingCharacters(in: .whitespaces).isEmpty {
                    result.blocks.append(Block(kind: .paragraph(text: suffix), quoteDepth: depth))
                }
                i += 1
                let end = offsets[i - 1] + (lines[i - 1] as NSString).length - (suffix as NSString).length
                result.syntax.ignored.append(NSRange(location: offsets[start], length: end - offsets[start]))
                continue
            }
            if !indented, isHTMLBlock(trimmed, inParagraph: !paragraph.isEmpty) {
                flush()
                let start = i
                let rawEnd = rawHTMLRx.firstMatch(in: trimmed, range: full(trimmed)).map {
                    "</" + sub(trimmed, $0.range(at: 1)).lowercased() + ">"
                }
                var html: [String] = [unquoted]
                i += 1
                while i < lines.count {
                    let next = quotePrefix(lines[i], limit: depth)
                    guard next.depth == depth else { break }
                    if let rawEnd {
                        if html.last?.lowercased().contains(rawEnd) == true { break }
                    } else if next.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    html.append(next.text)
                    i += 1
                }
                let visible = InlineMarkdown.displayedHTML(InlineMarkdown.parse(html.joined(separator: "\n")))
                let text = String(visible.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    result.blocks.append(Block(kind: .paragraph(text: InlineMarkdown.literal(text)), quoteDepth: depth))
                }
                result.syntax.ignored.append(sourceRange(from: start, to: i))
                continue
            }
            if depth > 0 {
                flush()
                separateInline(at: i)
                var quoteLines = [unquoted]
                i += 1
                while i < lines.count {
                    let next = quotePrefix(lines[i])
                    guard next.depth == depth, Fence(dedent(next.text, by: base))?.canOpen != true,
                          !next.text.trimmingCharacters(in: .whitespaces).hasPrefix("<!--") else { break }
                    quoteLines.append(next.text); i += 1
                }
                separateInline(at: i)
                if depth == 1, let first = quoteLines.first,
                   let callout = calloutRx.firstMatch(in: first, range: full(first)) {
                    let type = sub(first, callout.range(at: 1))
                    let title = sub(first, callout.range(at: 2))
                    result.blocks.append(Block(kind: .callout(kind: type.lowercased(),
                        title: title.isEmpty ? type.capitalized : title,
                        body: quoteLines.dropFirst().joined(separator: "\n"))))
                } else {
                    result.blocks.append(Block(kind: .quote(text: quoteLines.joined(separator: "\n")), quoteDepth: depth))
                }
                continue
            }

            if !indented, let heading = headingRx.firstMatch(in: trimmed, range: full(trimmed)) {
                flush()
                separateInline(at: i)
                separateInline(at: i + 1)
                let title = sub(trimmed, heading.range(at: 2))
                let text = closingHashes.stringByReplacingMatches(in: title, range: full(title), withTemplate: "")
                    .trimmingCharacters(in: .whitespaces)
                result.blocks.append(Block(kind: .heading(level: heading.range(at: 1).length,
                    text: text, anchor: offsets[i])))
                i += 1; continue
            }
            if !indented, !paragraph.isEmpty, setextRx.firstMatch(in: trimmed, range: full(trimmed)) != nil {
                let text = paragraph.joined(separator: " ")
                result.blocks.append(Block(kind: .heading(level: trimmed.hasPrefix("=") ? 1 : 2,
                    text: text, anchor: offsets[paragraphStart])))
                paragraph.removeAll(keepingCapacity: true)
                separateInline(at: i + 1)
                i += 1; continue
            }
            if !indented, hrRx.firstMatch(in: trimmed, range: full(trimmed)) != nil {
                flush()
                separateInline(at: i)
                result.blocks.append(Block(kind: .divider)); i += 1; continue
            }
            if !indented, paragraph.isEmpty, let definition = definitionRx.firstMatch(in: trimmed, range: full(trimmed)),
               let destination = referenceDestination(sub(trimmed, definition.range(at: 2))) {
                let key = referenceKey(sub(trimmed, definition.range(at: 1)))
                if !key.isEmpty {
                    if result.references[key] == nil { result.references[key] = destination }
                    result.syntax.ignored.append(sourceRange(from: i, to: i + 1))
                    i += 1; continue
                }
            }
            if !indented, let image = standaloneImage(trimmed) {
                flush()
                separateInline(at: i)
                separateInline(at: i + 1)
                result.blocks.append(Block(kind: image)); i += 1; continue
            }
            if !indented, trimmed.contains("|"), i + 1 < lines.count,
               let separator = tableSeparator(lines[i + 1]) {
                let headers = splitRow(trimmed)
                if headers.count == separator {
                    flush()
                    separateInline(at: i)
                    separateInline(at: i + 1)
                    var rows: [[String]] = []; i += 2
                    while i < lines.count, isTableRow(lines[i]) {
                        separateInline(at: i)
                        rows.append(splitRow(lines[i])); i += 1
                    }
                    separateInline(at: i)
                    result.blocks.append(Block(kind: .table(headers: headers, rows: rows))); continue
                }
            }
            if !indented, let marker = listRx.firstMatch(in: trimmed, range: full(trimmed)) {
                flush()
                separateInline(at: i)
                let symbol = sub(trimmed, marker.range(at: 1))
                let ordered = symbol.count > 1
                let body = sub(trimmed, marker.range(at: 2))
                // Marker and following whitespace set the content column for
                // this item. Tabs advance from the actual marker column.
                let bodyOffset = marker.range(at: 2).location
                let prefix = (trimmed as NSString).substring(to: bodyOffset)
                var column = columns + symbol.count
                for ch in prefix.dropFirst(symbol.count) { column += ch == "\t" ? 4 - column % 4 : 1 }
                let kind: Block.Kind
                if !ordered, let task = taskRx.firstMatch(in: body, range: full(body)) {
                    let mark = task.range(at: 1)
                    let leading = line.utf16.count - line.drop(while: { $0 == " " || $0 == "\t" }).utf16.count
                    kind = .task(checked: sub(body, mark).lowercased() == "x", indent: list.count,
                        text: sub(body, task.range(at: 2)), checkboxIndex: offsets[i] + leading + bodyOffset + mark.location)
                } else {
                    kind = .listItem(ordered: ordered, number: ordered ? (Int(symbol.dropLast()) ?? 1) : 0,
                                     indent: list.count, text: body)
                }
                list.append(ListItem(column: column, blockIndex: result.blocks.count, lastLine: body))
                result.blocks.append(Block(kind: kind))
                listGap = false
                i += 1; continue
            }
            if !list.isEmpty {
                continueList(trimmed); i += 1; continue
            }

            if paragraph.isEmpty { paragraphStart = i }
            paragraph.append(trimmed); i += 1
        }
        flush()
        return result
    }

    // MARK: Helpers

    private static func full(_ s: String) -> NSRange { NSRange(location: 0, length: (s as NSString).length) }

    private static func sub(_ s: String, _ range: NSRange) -> String {
        guard range.location != NSNotFound else { return "" }
        return (s as NSString).substring(with: range)
    }

    private static func quotePrefix(_ line: String, limit: Int = .max) -> (depth: Int, text: String) {
        var text = line[...]
        var depth = 0
        while depth < limit {
            let spaces = text.prefix(while: { $0 == " " }).count
            guard spaces <= 3, text.dropFirst(spaces).first == ">" else { break }
            text = text.dropFirst(spaces + 1)
            if text.first == " " || text.first == "\t" { text = text.dropFirst() }
            depth += 1
        }
        return (depth, String(text))
    }

    private static func frontmatterEnd(in lines: [String]) -> Int? {
        guard lines.first == "---",
              let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
        // A leading rule followed by a setext heading can also have two ---s.
        // Require a metadata-shaped first line when there is a payload.
        if let first = lines[1..<end].first(where: {
            let text = $0.trimmingCharacters(in: .whitespaces)
            return !text.isEmpty && !text.hasPrefix("#")
        }) {
            guard yamlKey.firstMatch(in: first, range: full(first)) != nil else { return nil }
        }
        return end
    }

    private static func standaloneImage(_ line: String) -> Block.Kind? {
        guard line.hasPrefix("![") else { return nil }
        if let wiki = imgWikiRx.firstMatch(in: line, range: full(line)) {
            return .image(alt: "", source: sub(line, wiki.range(at: 1)))
        }
        // Source positions distinguish adjacent images with the same URL.
        let parsed = InlineMarkdown.parse(line, sourcePositions: true)
        guard parsed.runs.count == 1, let url = parsed.runs.first?.imageURL else { return nil }
        let alt = String(parsed.characters)
        guard alt != "\u{FFFC}\u{FFFC}" else { return nil }
        return .image(alt: alt == "\u{FFFC}" ? "" : alt,
                      source: url.relativeString.removingPercentEncoding ?? url.relativeString)
    }

    private static func isHTMLBlock(_ text: String, inParagraph: Bool) -> Bool {
        guard text.hasPrefix("<") else { return false }
        if htmlBlockRx.firstMatch(in: text, range: full(text)) != nil { return true }
        // A standalone custom tag starts a block only between paragraphs.
        guard !inParagraph, text.hasSuffix(">") else { return false }
        let parsed = InlineMarkdown.parse(text)
        return !parsed.runs.isEmpty && parsed.runs.allSatisfy {
            $0.inlinePresentationIntent?.contains(.inlineHTML) == true
        }
    }

    private static func isTableRow(_ line: String) -> Bool {
        guard line.contains("|"), indentColumns(of: line) < 4 else { return false }
        let text = line.trimmingCharacters(in: .whitespaces)
        return Fence(line)?.canOpen != true && !text.hasPrefix(">") && !text.hasPrefix("<")
            && headingRx.firstMatch(in: text, range: full(text)) == nil
            && listRx.firstMatch(in: text, range: full(text)) == nil
    }

    private static func tableSeparator(_ line: String) -> Int? {
        guard line.contains("|"), indentColumns(of: line) < 4 else { return nil }
        let cells = splitRow(line)
        guard !cells.isEmpty,
              cells.allSatisfy({ tableCellSeparator.firstMatch(in: $0, range: full($0)) != nil })
        else { return nil }
        return cells.count
    }

    private static func splitRow(_ line: String) -> [String] {
        let ns = line as NSString
        let code = InlineMarkdown.codeSpans(in: ns, range: full(line)).map(\.whole)
        var cells: [String] = []
        var start = 0
        var slashes = 0
        for i in 0..<ns.length {
            let character = ns.character(at: i)
            if character == 124, slashes % 2 == 0, !InlineMarkdown.overlaps(NSRange(location: i, length: 1), code) {
                cells.append(sub(line, NSRange(location: start, length: i - start))
                    .trimmingCharacters(in: .whitespaces))
                start = i + 1
            }
            slashes = character == 92 ? slashes + 1 : 0
        }
        cells.append(ns.substring(from: start).trimmingCharacters(in: .whitespaces))
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func parseFrontmatter(_ lines: ArraySlice<String>) -> [Prop] {
        var props: [Prop] = []
        var i = lines.startIndex
        while i < lines.endIndex {
            let raw = lines[i]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            i += 1
            guard !trimmed.hasPrefix("#"), let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let scalar = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            var value: String
            if ["|", ">", "|-", ">-", "|+", ">+"].contains(scalar) {
                let start = i
                var indent: Int?
                let keyIndent = indentColumns(of: raw)
                while i < lines.endIndex {
                    if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        let width = indentColumns(of: lines[i])
                        guard width >= (indent ?? keyIndent + 1) else { break }
                        if indent == nil { indent = width }
                    }
                    i += 1
                }
                let body = lines[start..<i].map {
                    $0.trimmingCharacters(in: .whitespaces).isEmpty ? "" : dedent($0, by: indent ?? 0)
                }
                value = PropertyValues.blockScalar(body, indicator: scalar)
            } else {
                value = PropertyValues.normalize(scalar)
                if scalar.isEmpty {
                    var items: [String] = []
                    while i < lines.endIndex {
                        let item = lines[i].trimmingCharacters(in: .whitespaces)
                        guard item.hasPrefix("- ") else { break }
                        items.append(PropertyValues.unquote(item.dropFirst(2).trimmingCharacters(in: .whitespaces)))
                        i += 1
                    }
                    value = items.joined(separator: ", ")
                }
            }
            props.append(Prop(key: key, value: value))
        }
        return props
    }

    private static func referenceKey(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ").folding(options: .caseInsensitive, locale: nil)
    }

    private static func referenceDestination(_ value: String) -> String? {
        guard let match = referenceDestinationRx.firstMatch(in: value, range: full(value)) else { return nil }
        let destination = sub(value, match.range(at: 1))
        // Let the inline parser validate and interpret the destination just as
        // it would for an ordinary inline link, including entities and escapes.
        return InlineMarkdown.parse("[x](\(destination))").runs.first?.link?.absoluteString
    }

    private static func resolveReferences(in block: Block, using definitions: [String: String]) -> Block {
        func resolve(_ text: String) -> String {
            let matches = referenceRx.matches(in: text, range: full(text))
            guard !matches.isEmpty else { return text }
            let code = InlineMarkdown.codeSpans(in: text as NSString, range: full(text)).map(\.whole)
            let out = NSMutableString(string: text)
            for match in matches.reversed() where !InlineMarkdown.overlaps(match.range, code) {
                let label = sub(text, match.range(at: 1))
                let reference = sub(text, match.range(at: 2))
                guard let destination = definitions[referenceKey(reference.isEmpty ? label : reference)] else { continue }
                let escaped = destination.replacingOccurrences(of: "&", with: "&amp;")
                out.replaceCharacters(in: match.range, with: "[\(label)](<\(escaped)>)")
            }
            return out as String
        }

        let kind: Block.Kind
        switch block.kind {
        case let .heading(level, text, anchor): kind = .heading(level: level, text: resolve(text), anchor: anchor)
        case let .paragraph(text): kind = .paragraph(text: resolve(text))
        case let .listItem(ordered, number, indent, text):
            kind = .listItem(ordered: ordered, number: number, indent: indent, text: resolve(text))
        case let .task(checked, indent, text, index):
            kind = .task(checked: checked, indent: indent, text: resolve(text), checkboxIndex: index)
        case let .quote(text): kind = .quote(text: resolve(text))
        case let .callout(type, title, body):
            kind = .callout(kind: type, title: resolve(title), body: resolve(body))
        case let .table(headers, rows): kind = .table(headers: headers.map(resolve), rows: rows.map { $0.map(resolve) })
        default: return block
        }
        return Block(kind: kind, quoteDepth: block.quoteDepth, listContinuationDepth: block.listContinuationDepth)
    }

    /// Width of a line's leading whitespace in columns, tabs advancing to the
    /// next multiple of four (CommonMark §2.2).
    private static func indentColumns(of line: String) -> Int {
        var columns = 0
        for ch in line {
            if ch == " " { columns += 1 }
            else if ch == "\t" { columns += 4 - columns % 4 }
            else { break }
        }
        return columns
    }

    /// Remove up to `columns` of leading indentation, by column rather than by
    /// character: a tab that straddles the boundary is replaced by the spaces
    /// left over, and a line indented less than that is only trimmed of what it
    /// has.
    private static func dedent(_ line: String, by columns: Int) -> String {
        guard columns > 0 else { return line }
        var consumed = 0
        var index = line.startIndex
        while index < line.endIndex, consumed < columns {
            let ch = line[index]
            if ch == " " { consumed += 1 }
            else if ch == "\t" {
                let width = 4 - consumed % 4
                if consumed + width > columns {   // straddles: keep the excess as spaces
                    let excess = consumed + width - columns
                    return String(repeating: " ", count: excess) + line[line.index(after: index)...]
                }
                consumed += width
            } else { break }
            index = line.index(after: index)
        }
        return String(line[index...])
    }

}
