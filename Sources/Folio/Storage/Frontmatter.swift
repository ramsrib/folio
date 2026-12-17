import Foundation
import Yams

/// Structured YAML frontmatter parsed with Yams, preserving original key order
/// and exposing active agent-doc metadata (status, visibility, related paths,
/// external links, and tags).
enum Frontmatter {
    enum Value: Equatable, Sendable {
        case scalar(String)
        case list([String])
        case mapping([(String, String)])

        static func == (lhs: Value, rhs: Value) -> Bool {
            switch (lhs, rhs) {
            case let (.scalar(a), .scalar(b)): return a == b
            case let (.list(a), .list(b)): return a == b
            case let (.mapping(a), .mapping(b)):
                return a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: return false
            }
        }
    }

    struct Entry: Equatable, Sendable {
        let key: String
        let value: Value
    }

    struct ExternalLink: Equatable, Sendable {
        let label: String
        let url: String
    }

    struct Parsed: Equatable, Sendable {
        let entries: [Entry]
        /// The Markdown body with the leading `---` YAML fence stripped.
        let body: String
        /// 0-based count of lines consumed by the frontmatter block, so adding
        /// `bodyLineOffset` to a 1-based line inside `body` yields the exact
        /// 1-based line number in the original file.
        let bodyLineOffset: Int
        /// UTF-16 offset where `body` starts in the original file.
        let bodyCharOffset: Int

        var isEmpty: Bool { entries.isEmpty }

        func scalar(_ keys: String...) -> String? {
            for target in keys {
                if let entry = entries.first(where: { $0.key.caseInsensitiveCompare(target) == .orderedSame }),
                   case let .scalar(v) = entry.value, !v.isEmpty {
                    return v
                }
            }
            return nil
        }

        func list(_ keys: String...) -> [String] {
            for target in keys {
                guard let entry = entries.first(where: { $0.key.caseInsensitiveCompare(target) == .orderedSame })
                else { continue }
                switch entry.value {
                case .list(let items): return items.filter { !$0.isEmpty }
                case .scalar(let s) where !s.isEmpty: return [s]
                default: return []
                }
            }
            return []
        }

        var title: String? { scalar("title") }
        var status: String? { scalar("status", "stage") }
        var visibility: String? { scalar("visibility") }
        var lastUpdated: String? { scalar("last_updated", "updated", "date") }
        var started: String? { scalar("started") }
        var docType: String? { scalar("type") }
        var tags: [String] { list("tags").filter(TagSyntax.isValid) }

        /// Relative `.md` / `.html` / folder paths listed under `related:` in YAML.
        var relatedPaths: [String] {
            list("related").filter { !$0.contains("://") }
        }

        /// Named external URLs (Linear, Notion, PRs, etc.) for one-click header pills.
        var externalLinks: [ExternalLink] {
            var out: [ExternalLink] = []
            var seen: Set<String> = []
            for entry in entries {
                let lower = entry.key.lowercased()
                let vals: [String]
                switch entry.value {
                case .scalar(let s): vals = [s]
                case .list(let l): vals = l
                case .mapping: vals = []
                }
                for v in vals {
                    guard v.hasPrefix("https://") || v.hasPrefix("http://"),
                          seen.insert(v).inserted else { continue }
                    let label = Self.label(forKey: lower, url: v)
                    out.append(ExternalLink(label: label, url: v))
                }
            }
            return out
        }

        private static func label(forKey key: String, url: String) -> String {
            if key == "linear" || url.contains("linear.app") {
                if let issue = url.split(separator: "/").last, issue.contains("-") {
                    return String(issue)
                }
                return "Linear"
            }
            if key.contains("notion") || url.contains("notion.so") || url.contains("notion.site") {
                return "Notion"
            }
            if url.contains("github.com") { return "GitHub" }
            return key.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Split leading `---` YAML frontmatter from the Markdown body.
    /// Accepts both LF and CRLF line endings.
    static func split(_ text: String) -> (yaml: String, body: String, bodyLineOffset: Int, bodyCharOffset: Int)? {
        let ns = text as NSString
        guard ns.length >= 3 else { return nil }
        let firstLineEnd = lineEnd(in: ns, from: 0)
        let firstLine = ns.substring(with: NSRange(location: 0, length: firstLineEnd.contentEnd))
            .trimmingCharacters(in: .whitespaces)
        guard firstLine == "---" else { return nil }

        var pos = firstLineEnd.nextLineStart
        var lineIndex = 1
        let yamlStart = pos
        while pos < ns.length {
            let le = lineEnd(in: ns, from: pos)
            let trimmed = ns.substring(with: NSRange(location: pos, length: le.contentEnd - pos))
                .trimmingCharacters(in: .whitespaces)
            lineIndex += 1
            if trimmed == "---" || trimmed == "..." {
                let yaml = ns.substring(with: NSRange(location: yamlStart, length: pos - yamlStart))
                let body = ns.substring(from: le.nextLineStart)
                return (yaml, body, lineIndex, le.nextLineStart)
            }
            if le.nextLineStart <= pos { break }
            pos = le.nextLineStart
        }
        return nil
    }

    private static func lineEnd(in ns: NSString, from start: Int) -> (contentEnd: Int, nextLineStart: Int) {
        var i = start
        while i < ns.length {
            let c = ns.character(at: i)
            if c == 0x0A { return (i, i + 1) }
            if c == 0x0D {
                let next = (i + 1 < ns.length && ns.character(at: i + 1) == 0x0A) ? i + 2 : i + 1
                return (i, next)
            }
            i += 1
        }
        return (ns.length, ns.length)
    }

    /// Parse frontmatter into ordered entries + body + exact line/char offsets.
    static func parse(_ text: String) -> Parsed {
        guard let parts = split(text) else {
            return Parsed(entries: [], body: text, bodyLineOffset: 0, bodyCharOffset: 0)
        }
        let entries = parseYAML(parts.yaml)
        return Parsed(entries: entries, body: parts.body,
                      bodyLineOffset: parts.bodyLineOffset, bodyCharOffset: parts.bodyCharOffset)
    }

    /// Parse a YAML mapping with Yams, falling back to a simple line scan if
    /// an agent emitted unquoted colons or minor YAML syntax glitches.
    static func parseYAML(_ yaml: String) -> [Entry] {
        if let root = try? Yams.compose(yaml: yaml),
           case let .mapping(mapping) = root {
            var out: [Entry] = []
            for (kNode, vNode) in mapping {
                guard let key = scalarString(kNode), !key.isEmpty else { continue }
                if let val = convertNode(vNode) {
                    out.append(Entry(key: key, value: val))
                }
            }
            return out
        }
        return fallbackParse(yaml)
    }

    private static func scalarString(_ node: Yams.Node) -> String? {
        guard case let .scalar(s) = node else { return nil }
        let v = s.string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Treat bare YAML null/tilde/empty as empty scalar.
        if s.style == .plain && (v == "null" || v == "~") { return "" }
        return v
    }

    private static func convertNode(_ node: Yams.Node) -> Value? {
        switch node {
        case .scalar:
            let s = scalarString(node) ?? ""
            return s.isEmpty ? nil : .scalar(s)
        case .sequence(let seq):
            let items = seq.compactMap { elem -> String? in
                switch elem {
                case .scalar:
                    let s = scalarString(elem) ?? ""
                    return s.isEmpty ? nil : s
                default:
                    return (try? Yams.serialize(node: elem))?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return items.isEmpty ? nil : .list(items)
        case .mapping(let map):
            var pairs: [(String, String)] = []
            for (k, v) in map {
                guard let ks = scalarString(k), !ks.isEmpty else { continue }
                let vs: String
                switch v {
                case .scalar: vs = scalarString(v) ?? ""
                default: vs = (try? Yams.serialize(node: v))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
                if !vs.isEmpty { pairs.append((ks, vs)) }
            }
            return pairs.isEmpty ? nil : .mapping(pairs)
        case .alias:
            return nil
        }
    }

    /// Graceful line-by-line fallback when a file contains malformed YAML.
    private static func fallbackParse(_ yaml: String) -> [Entry] {
        var entries: [Entry] = []
        var activeKey: String?
        var activeList: [String] = []
        func flushList() {
            if let k = activeKey, !activeList.isEmpty {
                entries.append(Entry(key: k, value: .list(activeList)))
            }
            activeKey = nil
            activeList = []
        }
        for line in yaml.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if activeKey != nil {
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    let item = stripQuotes(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                    if !item.isEmpty { activeList.append(item) }
                    continue
                } else if line.first == " " || line.first == "\t" {
                    continue
                } else {
                    flushList()
                }
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if val.isEmpty {
                activeKey = key
            } else if val.hasPrefix("[") && val.hasSuffix("]") {
                let items = parseFlowList(String(val.dropFirst().dropLast()))
                if !items.isEmpty { entries.append(Entry(key: key, value: .list(items))) }
            } else {
                let clean = stripQuotes(val)
                if !clean.isEmpty { entries.append(Entry(key: key, value: .scalar(clean))) }
            }
        }
        flushList()
        return entries
    }

    private static let flowValue = try! NSRegularExpression(
        pattern: #"(?:[^,'"\]]+|"(?:[^"\\]|\\.)*"|'(?:[^']|'')*')+"#)

    private static func parseFlowList(_ inner: String) -> [String] {
        let range = NSRange(inner.startIndex..., in: inner)
        return flowValue.matches(in: inner, range: range).compactMap { match in
            guard let r = Range(match.range, in: inner) else { return nil }
            let s = stripQuotes(String(inner[r]).trimmingCharacters(in: .whitespaces))
            return s.isEmpty ? nil : s
        }
    }

    private static func stripQuotes(_ raw: String) -> String {
        if raw.count >= 2, let q = raw.first, (q == "\"" || q == "'"), raw.last == q {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    /// Raw `tags:` values, in document order, before validation.
    static func rawTags(in text: String) -> [String] {
        parse(text).list("tags")
    }

    /// Validated frontmatter tags.
    static func tags(in text: String) -> [String] {
        rawTags(in: text).filter(TagSyntax.isValid)
    }

    /// Relative paths listed under `related:` in frontmatter.
    static func relatedPaths(in text: String) -> [String] {
        parse(text).relatedPaths
    }
}
