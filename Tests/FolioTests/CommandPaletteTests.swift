import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Command palette")
struct CommandPaletteTests {
    @Test("The command palette lists window, folder picker, and note find commands")
    func paletteCommands() throws {
        try DocumentLinkTests.inVault { store, _, _ in
            let ui = UIState()
            let commands = CommandPaletteView.commands(vault: store, ui: ui, settings: AppSettings(), coordinator: nil)
            let titles = commands.map(\.title)
            #expect(titles.contains("New Window"))
            #expect(titles.contains("Open Folder as Repository…"))
            #expect(titles.contains("Find in Page"))
            let newWindow = try #require(commands.first { $0.title == "New Window" })
            #expect(newWindow.subtitle == "⌥⌘N")
            let find = try #require(commands.first { $0.title == "Find in Page" })
            var didOpen = false
            let observer = NotificationCenter.default.publisher(for: .folioFindInPage, object: ui).sink { _ in
                didOpen = true
            }
            withExtendedLifetime(observer) { find.run() }
            #expect(didOpen)
        }
    }
}
