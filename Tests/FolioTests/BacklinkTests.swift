import CoreServices
import Foundation
import Testing
@testable import Folio

@MainActor
struct BacklinkTests {
    @Test("Each repeated link has a distinct ID that survives a refresh")
    func repeatedLinks() throws {
        let line = "First [[Target]] and then [[Target]]"
        let fixture = try VaultFixture(["Target.md": "target", "Source.md": line])
        defer { fixture.remove() }
        let store = fixture.store
        store.select(try fixture.note("Target.md"))
        #expect(store.backlinks.map(\.context) == [line, line])
        let ids = store.backlinks.map(\.id)
        #expect(Set(ids).count == 2)

        store.refresh()
        #expect(store.backlinks.map(\.id) == ids)

        let source = try fixture.note("Source.md")
        try "\(line)\n[[Target]]".write(to: source, atomically: true, encoding: .utf8)
        let path = VaultRef(source).path
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: path)
        store.drainWatcherEvents([VaultEvent(path: path, flags: UInt32(kFSEventStreamEventFlagItemIsFile))])
        let updated = store.backlinks.map(\.id)
        #expect(Set(updated).count == 3)
        #expect(Array(updated.prefix(2)) == ids)
    }
}
