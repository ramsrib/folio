import Foundation

/// Which vault should hold a file that arrived from outside the app.
///
/// The window-routing layer needs this *before* a window exists, so it can't live
/// on `VaultStore` (which resolves the same way once it has one — tier 1 there is
/// "already in this window's vault").
@MainActor
enum VaultResolver {
    static var recentVaultURLs: [URL] {
        (UserDefaults.standard.array(forKey: FolioDefaults.recentVaults.key) as? [String] ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Deepest recent vault containing the file, else the file's own folder.
    static func vault(for file: URL) -> URL {
        deepestVault(containing: file, among: recentVaultURLs) ?? file.deletingLastPathComponent()
    }

    /// A vault reached through a short symlink is just as deep as its real path.
    /// Return the original URL so callers can still use its security scope.
    static func deepestVault(containing file: URL, among vaults: [URL]) -> URL? {
        let path = VaultRef(file).path
        return vaults.compactMap { vault -> (url: URL, depth: Int)? in
            let ref = VaultRef(vault)
            guard ref.contains(path), ref.exists else { return nil }
            return (vault, ref.path.count)
        }.max { $0.depth < $1.depth }?.url
    }

    /// The vault (and optional file) a `folio://` link addresses, so the router
    /// can send it to the window that owns that vault instead of to whichever
    /// window happens to be frontmost.
    static func destination(for url: URL) -> (vault: URL, file: URL?)? {
        guard url.scheme?.lowercased() == "folio" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        // Empty is absent — matching `VaultStore.parseFolioLink`, or an empty
        // `vault=` would resolve to the process's working directory.
        guard let vaultPath = items.first(where: { $0.name == "vault" })?.value,
              !vaultPath.isEmpty else { return nil }
        let vault = URL(fileURLWithPath: vaultPath, isDirectory: true)
        let file = items.first(where: { $0.name == "file" })?.value
            .map { vault.appendingPathComponent($0) }
        return (vault, file)
    }

    /// The file a *vault-less* `folio://open?file=/abs/path` link addresses — the
    /// form the `folio <file>` shell shim emits. Such a link names no vault, so
    /// `destination` can't place it; the router resolves it exactly like a plain
    /// file URL instead (owning window first, then `vault(for:)`).
    ///
    /// Everything `VaultStore.openFolioLink` would reject is rejected *here*, so a
    /// link the store will only beep at never reaches a window: routing a doomed
    /// link is not free — it can conjure a window (or claim an empty one) for a
    /// vault that then shows nothing. Hence the same host check as
    /// `parseFolioLink`, and the extension/existence checks `openExternalFile`
    /// applies. Relative paths go too: Folio's cwd is "/" under Launch Services,
    /// so resolving one here would address the wrong file.
    static func fileTarget(for url: URL) -> URL? {
        guard url.scheme?.lowercased() == "folio",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.host?.lowercased() == "open" else { return nil }
        let items = comps.queryItems ?? []
        let vault = items.first(where: { $0.name == "vault" })?.value ?? ""
        guard vault.isEmpty,
              let path = items.first(where: { $0.name == "file" })?.value,
              path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        guard VaultStore.supportedExtensions.contains(file.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }
}
