import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
struct VaultFixture {
    let root: URL
    let store: VaultStore

    init(_ notes: [String: String]) throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (path, text) in notes {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        store = VaultStore(vault: root)
        store.start()
    }

    func note(_ path: String) throws -> URL {
        try #require(store.files.first { $0.relativePath == path }?.id)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
