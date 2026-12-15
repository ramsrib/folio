import Testing
@testable import Folio

struct FuzzyMatchTests {
    @Test("Fuzzy matching is case-insensitive and preserves query order")
    func subsequence() throws {
        let hit = try #require(FuzzyMatch.match(query: "A D", in: "Architecture Decisions"))
        #expect(hit.matchedOffsets == [0, 13])
        #expect(FuzzyMatch.match(query: "da", in: "Architecture Decisions") == nil)
        #expect(FuzzyMatch.match(query: "  ", in: "Note") == .init(score: 0, matchedOffsets: []))
        #expect(FuzzyMatch.match(query: "strategy", in: "MigrationStrategy")?.matchedOffsets == Array(9...16))
    }

    @Test("Start and word-boundary matches rank above scattered letters")
    func ranking() throws {
        let boundary = try #require(FuzzyMatch.match(query: "AD", in: "Architecture Decisions"))
        let scattered = try #require(FuzzyMatch.match(query: "AD", in: "scattered letters and words"))
        #expect(boundary.score > scattered.score)
        let query = FuzzyMatch.queryCharacters("A D")
        #expect(FuzzyMatch.match(query: query, in: FuzzyMatch.Prepared("Architecture Decisions")) == boundary)
    }
}
