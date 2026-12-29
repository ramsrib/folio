import Foundation

/// A single Markdown or HTML document on disk. The file URL is the identity —
/// the filesystem is the source of truth.
struct MarkdownFile: Identifiable, Hashable, Sendable {
    let id: URL               // absolute file URL
    let name: String          // filename without extension (display title)
    let relativePath: String  // path relative to the repo/vault root
    let modifiedAt: Date      // last modification time for Recent/Changed sorting

    var url: URL { id }

    init(url: URL, vaultRoot: URL, modifiedAt: Date = .distantPast) {
        self.id = url
        self.name = url.deletingPathExtension().lastPathComponent
        let root = vaultRoot.path.hasSuffix("/") ? vaultRoot.path : vaultRoot.path + "/"
        self.relativePath = url.path.hasPrefix(root)
            ? String(url.path.dropFirst(root.count))
            : url.lastPathComponent
        self.modifiedAt = modifiedAt
    }
}
