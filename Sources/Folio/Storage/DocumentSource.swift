import Foundation

/// Read-only document repository boundary.
///
/// Today macOS runs `LocalRepoSource` directly against the local filesystem and
/// git. Keeping this narrow contract decoupled from the Swift Markdown→HTML
/// renderer ensures a future mobile companion (e.g. Tailscale-served daemon or
/// git-sync cache) plugs into the exact same reader without re-architecting UI
/// or rendering.
protocol DocumentSource: Sendable {
    var rootURL: URL { get }
    func readBytes(at url: URL) throws -> Data
    func gitSnapshot() -> GitRepoSnapshot
    func fileContent(at relativePath: String, gitRevision: String) -> String?
}

struct LocalRepoSource: DocumentSource {
    let rootURL: URL

    func readBytes(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func gitSnapshot() -> GitRepoSnapshot {
        GitRepoService.loadSnapshot(for: rootURL)
    }

    func fileContent(at relativePath: String, gitRevision: String) -> String? {
        GitRepoService.fileContent(at: relativePath, revision: gitRevision, in: rootURL)
    }
}
