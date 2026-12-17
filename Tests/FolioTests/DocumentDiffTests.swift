import Foundation
import Testing
@testable import Folio

@Suite("Document diff")
struct DocumentDiffTests {
    @Test("Identical documents produce an empty diff")
    func identical() {
        let md = "# Title\n\nSame paragraph.\n"
        let diff = DocumentDiff.compute(baseline: md, current: md)
        #expect(diff.isEmpty)
        #expect(diff.addedLines == 0)
        #expect(diff.removedLines == 0)
    }

    @Test("Added and deleted lines produce rendered diff classes and deleted blocks")
    func addedAndDeletedBlocks() {
        let old = """
        # Plan

        Old paragraph to remove.

        Kept section.
        """
        let new = """
        # Plan

        Kept section.

        New added paragraph.
        """
        let diff = DocumentDiff.compute(baseline: old, current: new)
        #expect(!diff.isEmpty)
        #expect(diff.addedLines > 0)
        #expect(diff.removedLines > 0)
        #expect(diff.overlay.deletedBeforeLine.values.flatMap { $0 }.joined().contains("Old paragraph to remove."))

        let rendered = MarkdownHTMLRenderer.render(new, options: .init(diffOverlay: diff.overlay))
        #expect(rendered.html.contains("folio-diff-added"))
        #expect(rendered.html.contains("folio-diff-del-block"))
        #expect(rendered.html.contains("Old paragraph to remove."))
        #expect(rendered.html.contains("New added paragraph."))

        // Paired modified paragraph produces word-level <del>/<ins> inside a single hunk
        let modDiff = DocumentDiff.compute(
            baseline: "Scale toward `legacy clusters` and simpler deploys.\n",
            current: "Scale toward `isolated cells` and simpler deploys.\n"
        )
        let modHTML = MarkdownHTMLRenderer.render("Scale toward `isolated cells` and simpler deploys.\n",
                                                  options: .init(diffOverlay: modDiff.overlay)).html
        #expect(modHTML.contains("folio-diff-hunk"))
        #expect(modHTML.contains("diff-word-del"))
        #expect(modHTML.contains("diff-word-ins"))
        #expect(!modHTML.contains("<pre>"))
    }

    @MainActor
    @Test("VaultStore tracks last-viewed snapshot independently from live disk reloads")
    func lastViewedBaseline() throws {
        let fixture = try VaultFixture(["note.md": "# v1\n\nInitial text.\n"])
        defer { fixture.remove() }
        let note = try fixture.note("note.md")
        fixture.store.select(note)
        #expect(fixture.store.baselineContent(for: note, mode: .lastViewed) == "# v1\n\nInitial text.\n")

        // Agent edits the file on disk and Folio reloads it live.
        try "# v2\n\nUpdated text.\n".write(to: note, atomically: true, encoding: .utf8)
        fixture.store.refresh()

        #expect(fixture.store.content == "# v2\n\nUpdated text.\n")
        #expect(fixture.store.baselineContent(for: note, mode: .lastViewed) == "# v1\n\nInitial text.\n")

        // Marking seen advances the baseline.
        fixture.store.markViewedSnapshot(for: note)
        #expect(fixture.store.baselineContent(for: note, mode: .lastViewed) == "# v2\n\nUpdated text.\n")
    }
}
