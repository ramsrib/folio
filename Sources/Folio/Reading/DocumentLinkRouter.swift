import SwiftUI
#if os(macOS)
import AppKit
#endif

enum DocumentLinkRouter {
    @MainActor static func route(_ url: URL, to vault: VaultStore, inNewTab: Bool = false) -> Bool {
        if let wiki = wikilink(url) {
            vault.openWikilink(wiki.path, heading: wiki.heading, inNewTab: inNewTab)
            return true
        }
        if url.isFileURL, let components = URLComponents(url: url, resolvingAgainstBaseURL: true) {
            let fragment = components.percentEncodedFragment.map { "#" + $0 } ?? ""
            vault.openLocalLink(components.percentEncodedPath + fragment)
            return true
        }
        if url.scheme == nil {
            vault.openLocalLink(url.absoluteString)
            return true
        }
        return false
    }

    @MainActor static func open(_ url: URL, in vault: VaultStore) -> Bool {
        #if os(macOS)
        let newTab = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        if route(url, to: vault, inNewTab: newTab) { return true }
        return url.scheme != nil && NSWorkspace.shared.open(url)
        #else
        return route(url, to: vault)
        #endif
    }

    static func wikilink(_ url: URL) -> (path: String, heading: String?)? {
        guard url.scheme == "folio", url.host == "wikilink",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let target = items.first(where: { $0.name == "target" })?.value else { return nil }
        if let heading = items.first(where: { $0.name == "heading" }) {
            return (target, heading.value)
        }
        // The editor's older URLs carry the original wikilink, including any alias.
        let raw = target.components(separatedBy: "|")[0]
        return splitFragment(raw, decode: false)
    }

    static func splitFragment(_ raw: String, decode: Bool = true) -> (path: String, heading: String?) {
        let parts = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        func value(_ part: Substring) -> String {
            let string = String(part)
            return decode ? string.removingPercentEncoding ?? string : string
        }
        return (parts.first.map(value) ?? "", parts.dropFirst().first.map(value))
    }

    @MainActor static func headingAnchor(_ fragment: String, in blocks: [Block]) -> Int? {
        let fragment = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        var usedSlugs: Set<String> = []
        for block in blocks {
            guard case let .heading(_, raw, anchor) = block.kind else { continue }
            // Remove optional closing ATX markers before comparing the displayed title.
            let title = raw.replacingOccurrences(of: #"[ \t]+#+[ \t]*$"#, with: "",
                                                 options: .regularExpression)
            let text = String(InlineMarkdown.render(title, codeSize: 12).characters)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let base = text.lowercased().reduce(into: "") { slug, character in
                if character.isWhitespace { slug.append("-") }
                else if character.isLetter || character.isNumber || character == "-" || character == "_" {
                    slug.append(character)
                }
            }
            var slug = base
            var suffix = 0
            while !usedSlugs.insert(slug).inserted {
                suffix += 1
                slug = "\(base)-\(suffix)"
            }
            if text.caseInsensitiveCompare(fragment) == .orderedSame
                || slug.caseInsensitiveCompare(fragment) == .orderedSame { return anchor }
        }
        return nil
    }
}
