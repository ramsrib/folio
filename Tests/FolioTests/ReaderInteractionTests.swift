import AppKit
import Testing
@testable import Folio

@MainActor
@Suite("Reader interactions")
struct ReaderInteractionTests {
    @Test("A task checkbox exposes its label and checked value and handles Control–Return")
    func accessibleTask() throws {
        let source = "Intro\n\n- [x] Ship it\n\nNext line"
        let blocks = MarkdownParser.parse(source)
        var toggled: [Int] = []
        let renderer = NoteTextRenderer(bodySize: 17, family: .system, contentWidth: 660,
                                        onToggleTask: { toggled.append($0) })
        let tv = NoteContentTextView(usingTextLayoutManager: true)
        tv.onToggleTask = { toggled.append($0) }
        tv.textStorage?.setAttributedString(renderer.render(blocks))
        let storage = try #require(tv.textStorage)
        let offset = (tv.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(storage.attribute(.attachment, at: offset,
                                                        effectiveRange: nil) as? TaskCheckboxAttachment)
        let layout = try #require(tv.textLayoutManager)
        let range = try #require(layout.textRange(for: NSRange(location: offset, length: 1)))
        let provider = try #require(attachment.viewProvider(for: tv, location: range.location,
                                                             textContainer: tv.textContainer))
        provider.loadView()
        let checkbox = try #require(provider.view as? NSButton)
        #expect(checkbox.accessibilityLabel() == "Ship it")
        #expect(checkbox.accessibilityRole() == .checkBox)
        #expect(checkbox.state == .on)
        #expect(checkbox.accessibilityValue() as? Int == 1)
        #expect(checkbox.accessibilityPerformPress())

        let taskText = (tv.string as NSString).range(of: "Ship it")
        tv.setSelectedRange(taskText)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
                                                 timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        tv.keyDown(with: event)
        let marker = (source as NSString).range(of: "[x]").location + 1
        #expect(toggled == [marker, marker])
        #expect(tv.checkboxIndex(on: NSRange(location: taskText.location, length: taskText.length + 2)) == nil)
        #expect(tv.checkboxIndex(on: NSRange(location: 0, length: 0)) == nil)
    }

    @Test("Table and properties attachments get the same local URL action")
    func hostedLinks() throws {
        try DocumentLinkTests.inVault { store, first, other in
            let renderer = NoteTextRenderer(bodySize: 17, family: .system, contentWidth: 660,
                                            onOpenLink: { DocumentLinkRouter.route($0, to: store) })
            let blocks = [Block(kind: .properties([])), Block(kind: .table(headers: ["Title"], rows: [["Row"]]))]
            let rendered = renderer.render(blocks)
            for offset in [0, 2] {
                store.select(first)
                let attachment = try #require(rendered.attribute(.attachment, at: offset,
                                                                 effectiveRange: nil) as? HostedBlockAttachment)
                attachment.openURL(URL(string: "Other%20%231.md#setup")!)
                #expect(store.selection == other)
                #expect(store.scrollRequest == (store.content as NSString).range(of: "## Setup", options: .backwards).location)
            }
        }
    }

    @Test("A heading request waits until the destination text is rendered")
    func waitsForDestination() async {
        let content = "Intro\n\n## Setup"
        let note = URL(fileURLWithPath: "/vault/other.md")
        var consumed = 0
        func config(ready: Bool) -> NoteTextView {
            NoteTextView(blocks: MarkdownParser.parse(content), renderKey: content,
                         bodySize: 17, family: .system, readableWidth: 660, background: .textBackgroundColor,
                         selectionHighlight: nil, textColor: .labelColor, secondaryTextColor: .secondaryLabelColor,
                         findMatch: Highlight(background: .yellow), findCurrentMatch: Highlight(background: .orange),
                         noteID: note, isActive: true, find: FindModel(), paletteShown: false,
                         scrollRequest: 7, headingsReady: ready, vaultURL: nil, loadRemoteImages: false,
                         onConsumedScrollRequest: { consumed += 1 })
        }

        let pending = config(ready: false)
        let coordinator = pending.makeCoordinator()
        let view = NoteContentTextView(usingTextLayoutManager: true)
        coordinator.textView = view
        coordinator.applyScrollRequest()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(consumed == 0)

        let destination = config(ready: true)
        coordinator.parent = destination
        coordinator.render(destination)
        coordinator.applyScrollRequest()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(consumed == 1)
        #expect(view.string.contains("Setup"))
    }

    @Test("Reader keys pass through while writing or a palette is open")
    func readerKeys() {
        #expect(KeyboardScroller.canScroll(isActive: true, paletteShown: false))
        #expect(!KeyboardScroller.canScroll(isActive: true, paletteShown: true))
        #expect(!KeyboardScroller.canScroll(isActive: false, paletteShown: false))
    }
}
