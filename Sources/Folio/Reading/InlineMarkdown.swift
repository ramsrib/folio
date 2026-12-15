import Foundation
import SwiftUI

/// Renders inline Markdown for both readers. Folio's extensions are rewritten
/// before Foundation parses the standard inline syntax.
enum InlineMarkdown {
    private static let wiki = try! NSRegularExpression(pattern: #"\[\[([^\]\n]+)\]\]"#)
    private static let highlight = try! NSRegularExpression(pattern: #"==([^=\n]+)=="#)
    private static let htmlBreak = try! NSRegularExpression(pattern: #"(?i)^<br[ \t]*/?>$"#)
    private static let htmlToken = try! NSRegularExpression(pattern: #"<!--[\s\S]*?-->|<(?:[^"'<>]|"[^"]*"|'[^']*')*>"#)
    static let tagColor = Color.accentColor.opacity(0.85)

    /// The macOS renderer supplies its own fonts per block, so the shared parse
    /// keeps presentation intent and leaves font sizes to the two readers.
    private struct CachedLine {
        let parsed: AttributedString
        var styled: (size: CGFloat, text: AttributedString)?
    }
    @MainActor private static var cache: [String: CachedLine] = [:]

    @MainActor static func render(_ raw: String, codeSize: CGFloat) -> AttributedString {
        if let styled = cache[raw]?.styled, styled.size == codeSize { return styled.text }
        var rendered = parsed(raw)
        let codeRanges = rendered.runs.compactMap {
            $0.inlinePresentationIntent?.contains(.code) == true ? $0.range : nil
        }
        for range in codeRanges {
            rendered[range].font = .system(size: codeSize, design: .monospaced)
            rendered[range].backgroundColor = Color.primary.opacity(0.06)
        }
        cache[raw]?.styled = (codeSize, rendered)
        return rendered
    }

    @MainActor static func parsed(_ raw: String) -> AttributedString {
        if let hit = cache[raw] { return hit.parsed }
        let parsed = styleTags(displayedHTML(parse(transform(raw))))
        if cache.count >= 4096 { cache.removeAll(keepingCapacity: true) }
        cache[raw] = CachedLine(parsed: parsed)
        return parsed
    }

    static func parse(_ source: String, sourcePositions: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible,
            appliesSourcePositionAttributes: sourcePositions)
        return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
    }

    static func displayedHTML(_ parsed: AttributedString) -> AttributedString {
        guard parsed.runs.contains(where: { $0.inlinePresentationIntent?.contains(.inlineHTML) == true })
        else { return parsed }
        var out = AttributedString()
        for run in parsed.runs {
            if run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                let html = String(parsed[run.range].characters)
                let range = NSRange(html.startIndex..., in: html)
                htmlToken.enumerateMatches(in: html, range: range) { match, _, _ in
                    guard let match else { return }
                    let token = (html as NSString).substring(with: match.range)
                    if htmlBreak.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil {
                        out += AttributedString("\n")
                    }
                }
            } else {
                out += AttributedString(parsed[run.range])
            }
        }
        return out
    }

    private static func styleTags(_ parsed: AttributedString) -> AttributedString {
        let text = String(parsed.characters)
        let matches = TagSyntax.regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return parsed }
        var out = parsed
        for match in matches {
            guard let plain = Range(match.range, in: text),
                  let start = AttributedString.Index(plain.lowerBound, within: out),
                  let end = AttributedString.Index(plain.upperBound, within: out) else { continue }
            let range = start..<end
            guard out[range].runs.allSatisfy({
                $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true
            }) else { continue }
            out[range].foregroundColor = tagColor
        }
        return out
    }

    /// Rewrite Folio's extensions while leaving literal code spans intact.
    static func transform(_ raw: String) -> String {
        let unmarked = replacing(highlight, in: raw) { $0 }
        return replacing(wiki, in: unmarked) { inner in
            let link = Wikilink(inner)
            guard let url = link.url else { return nil }
            return "[\(literal(link.display))](<\(url.absoluteString)>)"
        }
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String,
                                  with replacement: (String) -> String?) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let code = codeSpans(in: ns, range: NSRange(location: 0, length: ns.length)).map(\.whole)
        let out = NSMutableString(string: text)
        for match in matches.reversed() where !overlaps(match.range, code) {
            if let value = replacement(ns.substring(with: match.range(at: 1))) {
                out.replaceCharacters(in: match.range, with: value)
            }
        }
        return out as String
    }

    static func literal(_ text: String) -> String {
        let punctuation = #"\`*_{}[]<>()#+-.!|~&="#
        return text.reduce(into: "") { out, character in
            if punctuation.contains(character) { out.append("\\") }
            out.append(character)
        }
    }

    struct Wikilink {
        let target: String
        let heading: String?
        let display: String

        init(_ inner: String) {
            let parts = inner.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let address = parts[0]
            let components = address.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            target = String(components[0])
            heading = components.count == 2 ? String(components[1]) : nil
            display = parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : String(address)
        }

        var url: URL? {
            var components = URLComponents()
            components.scheme = "folio"
            components.host = "wikilink"
            var items = [URLQueryItem(name: "target", value: target)]
            if let heading { items.append(URLQueryItem(name: "heading", value: heading)) }
            components.queryItems = items
            return components.url
        }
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

    struct CodeSpan {
        let whole: NSRange
        let body: NSRange
    }

    /// An opener pairs with the next backtick run of the same length. Escapes
    /// can quote an opening backtick, while backslashes inside code are literal.
    static func codeSpans(in ns: NSString, range: NSRange) -> [CodeSpan] {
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
