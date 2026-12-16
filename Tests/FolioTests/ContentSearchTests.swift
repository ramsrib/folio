import Foundation
import Synchronization
import Testing
@testable import Folio

struct ContentSearchTests {
    @Test("Queries split into words or a single straight or curly quoted phrase")
    func terms() {
        #expect(ContentSearchModel.terms(from: "  alpha\t beta  ") == ["alpha", "beta"])
        #expect(ContentSearchModel.terms(from: #" "alpha beta" "#) == ["alpha beta"])
        #expect(ContentSearchModel.terms(from: "“alpha beta”") == ["alpha beta"])
        #expect(ContentSearchModel.terms(from: #"" ""#) == [])
        #expect(ContentSearchModel.terms(from: " \t ") == [])
    }

    @Test("Matches require every term and carry ranges and file-wide jump occurrences")
    func matches() throws {
        let text = " ALPHA only\n beta first\n 😀 alpha BETA and alpha "
        let (count, snippets) = ContentSearchModel.matches(in: text, terms: ["alpha", "beta"], cap: 1)
        #expect(count == 5)
        let snippet = try #require(snippets.first)
        #expect(snippets.count == 1)
        #expect(snippet.line == "😀 alpha BETA and alpha")
        #expect(snippet.ranges.map { String(snippet.line[$0]) } == ["alpha", "BETA", "alpha"])
        #expect(snippet.jumpTerm == "alpha")
        #expect(snippet.jumpOccurrence == 1)
        #expect(ContentSearchModel.matches(in: text, terms: ["alpha", "missing"], cap: 4).0 == 0)
        #expect(ContentSearchModel.matches(in: text, terms: ["alpha beta"], cap: 4).0 == 1)
    }

    @MainActor
    @Test("A newer keystroke reuses text read by an interrupted cold scan", .timeLimit(.minutes(1)))
    func interruptedSearch() async throws {
        let fixture = try VaultFixture(["First.md": "alpha beta", "Second.md": "beta"])
        defer { fixture.remove() }
        let first = try fixture.note("First.md")
        let second = try fixture.note("Second.md")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let reads = Mutex<[URL: Int]>([:])
        let model = ContentSearchModel { url in
            #expect(!Thread.isMainThread)
            let count = reads.withLock { counts in
                counts[url, default: 0] += 1
                return counts[url, default: 0]
            }
            let text = try? String(contentsOf: url, encoding: .utf8)
            if url == first, count == 1 {
                signal.yield()
                signal.finish()
                _ = release.wait(timeout: .now() + 5)
            }
            return text
        }

        model.search("alpha", files: fixture.store.files)
        for await _ in started { break }
        // An intervening debounce can also be cancelled before its scan starts.
        model.search("alph", files: fixture.store.files)
        let final = model.search("beta", files: fixture.store.files)
        release.signal()
        await final?.value

        #expect(reads.withLock { $0 } == [first: 1, second: 1])
        #expect(model.totalFiles == 2)
        #expect(model.totalMatches == 2)
        #expect(model.results.map(\.file.name) == ["First", "Second"])
        #expect(model.results.flatMap(\.snippets).map(\.jumpTerm) == ["beta", "beta"])
    }

    @MainActor
    @Test("A note saved after the tree was built is searched as it is now", .timeLimit(.minutes(1)))
    func savedNoteIsFresh() async throws {
        let fixture = try VaultFixture(["Note.md": "alpha"])
        defer { fixture.remove() }
        let files = fixture.store.files
        let model = ContentSearchModel()
        await model.search("alpha", files: files)?.value
        #expect(model.totalMatches == 1)

        // A content-only save doesn't rebuild the tree, so the same file list
        // (and its URLs, with their cached resource values) comes back.
        let url = try fixture.note("Note.md")
        try "gamma".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: url.path)
        await model.search("gamma", files: files)?.value
        #expect(model.totalMatches == 1)
    }
}
