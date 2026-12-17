import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Lightweight syntax highlighter for code blocks in Reading mode. Comments
/// follow the fence language, while keywords and literals share a vocabulary.
enum CodeHighlighter {
    private static func mono(_ size: CGFloat) -> PlatformFont {
        PlatformFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    private static let keywords: Set<String> = [
        "func", "function", "fn", "def", "let", "var", "const", "val", "mut",
        "if", "else", "elif", "for", "while", "do", "switch", "case", "default",
        "break", "continue", "return", "yield", "guard", "defer", "in", "of",
        "class", "struct", "enum", "protocol", "interface", "extension", "trait",
        "import", "export", "from", "package", "module", "use", "using", "namespace",
        "public", "private", "protected", "internal", "static", "final", "override",
        "async", "await", "try", "catch", "throw", "throws", "finally",
        "new", "this", "self", "super", "nil", "null", "none", "true", "false",
        "void", "int", "string", "bool", "float", "double", "char", "type",
        "extends", "implements", "where", "as", "is", "and", "or", "not", "with",
        "lambda", "pass", "end", "then", "begin", "match", "when", "go", "defer",
    ]

    private static func rx(_ p: String, _ opts: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: opts)
    }
    private static let identifier = rx("\\b[A-Za-z_][A-Za-z0-9_]*\\b")
    private static let number = rx("\\b\\d[\\d_]*(?:\\.\\d+)?\\b")
    private static let string = #""[^"\n]*"|'[^'\n]*'|`[^`]*`"#
    private static let stringsOnly = tokens()
    private static let hashComments = tokens(##"#[^\n]*"##)
    private static let shellComments = tokens(##"(?<![^\s;|&()<>])#[^\n]*"##)
    private static let slashComments = tokens(#"//[^\n]*|/\*.*?\*/"#)
    private static let dashComments = tokens(#"--[^\n]*"#)
    private static let htmlComments = tokens(#"<!--.*?-->"#)

    private static func tokens(_ comments: String? = nil) -> NSRegularExpression {
        rx("(" + string + ")" + (comments.map { "|(?:" + $0 + ")" } ?? ""), [.dotMatchesLineSeparators])
    }

    private static func tokens(for language: String) -> NSRegularExpression {
        switch language.lowercased() {
        case "sh", "shell", "bash", "zsh": return shellComments
        case "py", "python", "rb", "ruby", "yaml", "yml", "toml", "make", "makefile": return hashComments
        case "c", "h", "cpp", "c++", "cc", "hpp", "cxx", "objc", "objective-c", "csharp", "cs", "c#",
             "js", "javascript", "jsx", "ts", "typescript", "tsx", "swift", "go", "golang",
             "rust", "rs", "java", "kt", "kotlin", "css": return slashComments
        case "sql", "lua", "hs", "haskell": return dashComments
        case "html", "xml", "md", "markdown": return htmlComments
        default: return stringsOnly
        }
    }

    /// Highlighted-block memo — same rationale as `InlineMarkdown`'s cache: the
    /// regex passes re-ran for every visible code block on every tab switch.
    @MainActor private static var cache: [String: NSAttributedString] = [:]

    @MainActor static func highlight(_ code: String, language: String, size: CGFloat) -> AttributedString {
        AttributedString(highlightNS(code, language: language, size: size))
    }

    /// The same highlight as `highlight`, kept in its native form. Reading mode
    /// composes one `NSAttributedString` for the whole note, so converting to
    /// `AttributedString` and back would be pure loss.
    @MainActor static func highlightNS(_ code: String, language: String, size: CGFloat) -> NSAttributedString {
        let key = "\(size)\u{0}" + language + "\u{0}" + code
        if let hit = cache[key] { return hit }
        let rendered = highlightUncached(code, language: language, size: size)
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        cache[key] = rendered
        return rendered
    }

    private static func highlightUncached(_ code: String, language: String, size: CGFloat) -> NSAttributedString {
        let storage = NSMutableAttributedString(
            string: code, attributes: [.font: mono(size), .foregroundColor: PlatformColor.pLabel])
        let full = NSRange(location: 0, length: (code as NSString).length)
        let ns = code as NSString

        // Keywords (applied first; strings/comments override them where overlapping).
        identifier.enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m else { return }
            if keywords.contains(ns.substring(with: m.range)) {
                storage.addAttribute(.foregroundColor, value: PlatformColor.systemPink, range: m.range)
            }
        }
        apply(number, code, full, storage, .systemOrange)
        // A comment marker inside a string is literal, and the same goes for
        // quotes inside a comment. A combined scan lets the first token win.
        tokens(for: language).enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m else { return }
            let color: PlatformColor = m.range(at: 1).location == NSNotFound ? .pSecondaryLabel : .systemGreen
            storage.addAttribute(.foregroundColor, value: color, range: m.range)
        }

        return storage
    }

    private static let sqlKeywords: Set<String> = [
        "select", "from", "where", "join", "left", "right", "inner", "outer", "full",
        "on", "as", "group", "by", "order", "having", "limit", "offset", "distinct",
        "insert", "into", "values", "update", "set", "delete", "create", "alter", "drop",
        "table", "index", "view", "role", "grant", "revoke", "begin", "commit", "rollback",
        "and", "or", "not", "in", "is", "null", "exists", "between", "like", "ilike",
        "case", "when", "then", "else", "end", "union", "all", "with", "returning",
    ]

    /// Pure HTML syntax highlighting emitting `<span class="tok-...">` spans.
    /// Zero JS cost and safe to run off the main actor.
    nonisolated static func highlightHTML(_ code: String, language: String) -> String {
        let lang = language.lowercased()
        if lang == "diff" || lang == "patch" {
            return code.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
                let escaped = escapeHTML(String(line))
                if line.hasPrefix("+++") || line.hasPrefix("---") {
                    return "<span class=\"tok-comment\">\(escaped)</span>"
                } else if line.hasPrefix("+") {
                    return "<span class=\"tok-diff-add\">\(escaped)</span>"
                } else if line.hasPrefix("-") {
                    return "<span class=\"tok-diff-del\">\(escaped)</span>"
                } else if line.hasPrefix("@@") {
                    return "<span class=\"tok-diff-hunk\">\(escaped)</span>"
                }
                return escaped
            }.joined(separator: "\n")
        }

        let ns = code as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard full.length > 0 else { return "" }

        // 1. Collect high-priority string & comment spans (they mask everything inside).
        var spans: [(range: NSRange, cls: String)] = []
        tokens(for: lang).enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m, m.range.length > 0 else { return }
            let cls = m.range(at: 1).location == NSNotFound ? "tok-comment" : "tok-string"
            spans.append((m.range, cls))
        }
        let masks = spans.map(\.range)

        func overlapsMask(_ r: NSRange) -> Bool {
            // Binary search over sorted non-overlapping masks
            var lo = 0, hi = masks.count - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let m = masks[mid]
                if NSMaxRange(r) <= m.location { hi = mid - 1 }
                else if r.location >= NSMaxRange(m) { lo = mid + 1 }
                else { return true }
            }
            return false
        }

        // 2. Keywords & numbers outside strings/comments.
        let isSQL = lang == "sql" || lang == "postgres" || lang == "postgresql" || lang == "psql" || lang == "duckdb"
        identifier.enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m, !overlapsMask(m.range) else { return }
            let word = ns.substring(with: m.range)
            if keywords.contains(word) || (isSQL && sqlKeywords.contains(word.lowercased())) {
                spans.append((m.range, "tok-keyword"))
            }
        }
        number.enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m, !overlapsMask(m.range) else { return }
            spans.append((m.range, "tok-number"))
        }

        spans.sort { $0.range.location < $1.range.location }

        var out = ""
        out.reserveCapacity(code.utf8.count + spans.count * 28)
        var cursor = 0
        for (range, cls) in spans {
            guard range.location >= cursor else { continue }
            if range.location > cursor {
                out += escapeHTML(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            }
            out += "<span class=\"\(cls)\">"
            out += escapeHTML(ns.substring(with: range))
            out += "</span>"
            cursor = NSMaxRange(range)
        }
        if cursor < full.length {
            out += escapeHTML(ns.substring(from: cursor))
        }
        return out
    }

    nonisolated static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func apply(_ regex: NSRegularExpression, _ code: String, _ full: NSRange,
                              _ storage: NSMutableAttributedString, _ color: PlatformColor) {
        regex.enumerateMatches(in: code, range: full) { m, _, _ in
            guard let m else { return }
            storage.addAttribute(.foregroundColor, value: color, range: m.range)
        }
    }
}
