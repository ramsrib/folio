import Foundation
import Testing
@testable import Folio

struct FolioDefaultsTests {
    @Test("Every Folio defaults key is in the snake_case registry")
    func keys() {
        let expected: Set<String> = [
            "folio.active_by_vault", "folio.body_font_size", "folio.did_migrate_single_vault",
            "folio.expanded_by_vault", "folio.external_editor", "folio.font_smoothing", "folio.full_width",
            "folio.include_ignored_files", "folio.line_breaks", "folio.load_remote_images", "folio.open_vaults",
            "folio.preserve_line_breaks", "folio.readable_width", "folio.reading_font", "folio.recent_vaults",
            "folio.recents_by_vault", "folio.show_inline_title", "folio.show_sidebar", "folio.sidebar_mode",
            "folio.sidebar_width", "folio.tabs_by_vault",
            "folio.theme", "folio.vault_bookmark", "folio.vault_path", "folio.wide_notes", "folio.window_frames_by_vault",
        ]
        let actual = FolioDefaults.allCases.map(\.key)
        #expect(Set(actual) == expected)
        #expect(actual.count == expected.count)
        for key in actual {
            #expect(key.range(of: #"^folio\.[a-z]+(?:_[a-z]+)*$"#, options: .regularExpression) != nil)
        }
    }

    @Test("Legacy values move once, existing values win, and Apple preferences are preserved")
    func migration() throws {
        let suite = "folio-defaults-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let oldKeys: [FolioDefaults: String] = [
            .activeByVault: "folio.activeByVault", .bodyFontSize: "folio.bodyFontSize",
            .didMigrateSingleVault: "folio.didMigrateSingleVault", .expandedByVault: "folio.expandedByVault",
            .fontSmoothing: "folio.fontSmoothing", .fullWidth: "folio.fullWidth",
            .lineBreaks: "folio.lineBreaks", .openVaults: "folio.openVaults",
            .preserveLineBreaks: "folio.preserveLineBreaks", .readableWidth: "folio.readableWidth",
            .readingFont: "folio.readingFont", .recentVaults: "folio.recentVaults",
            .recentsByVault: "folio.recentsByVault", .showInlineTitle: "folio.showInlineTitle",
            .tabsByVault: "folio.tabsByVault", .vaultBookmark: "folio.vaultBookmark",
            .vaultPath: "folio.vaultPath",
        ]
        for key in oldKeys.values { defaults.set("legacy", forKey: key) }
        defaults.set(false, forKey: FolioDefaults.fullWidth.key)
        defaults.set([String](), forKey: FolioDefaults.recentVaults.key)
        defaults.set("dark", forKey: FolioDefaults.theme.key)
        defaults.set(2, forKey: "AppleFontSmoothing")
        let firstPath = "/vault/Keep My Case"
        let secondPath = "/vault/Other"
        defaults.set("stale", forKey: "folio.windowFrame:\(firstPath)")
        defaults.set("legacy frame", forKey: "folio.windowFrame:\(secondPath)")
        defaults.set([firstPath: "current frame"], forKey: FolioDefaults.windowFramesByVault.key)

        FolioDefaults.migrate(in: defaults)

        for (setting, oldKey) in oldKeys {
            #expect(defaults.object(forKey: oldKey) == nil)
            if setting != .fullWidth, setting != .recentVaults {
                #expect(defaults.string(forKey: setting.key) == "legacy")
            }
        }
        #expect(defaults.object(forKey: FolioDefaults.fullWidth.key) as? Bool == false)
        #expect(defaults.array(forKey: FolioDefaults.recentVaults.key)?.isEmpty == true)
        #expect(defaults.string(forKey: FolioDefaults.theme.key) == "dark")
        #expect(defaults.integer(forKey: "AppleFontSmoothing") == 2)
        #expect(defaults.dictionary(forKey: FolioDefaults.windowFramesByVault.key) as? [String: String] ==
                [firstPath: "current frame", secondPath: "legacy frame"])
        #expect(defaults.object(forKey: "folio.windowFrame:\(firstPath)") == nil)
        #expect(defaults.object(forKey: "folio.windowFrame:\(secondPath)") == nil)

        defaults.removeObject(forKey: FolioDefaults.tabsByVault.key)
        FolioDefaults.migrate(in: defaults)
        #expect(defaults.object(forKey: FolioDefaults.tabsByVault.key) == nil)
    }

    @MainActor
    @Test("Per-page wide layout toggles independently per document")
    func perPageWideLayout() {
        let prevWide = UserDefaults.standard.object(forKey: FolioDefaults.wideNotes.key)
        let prevFull = UserDefaults.standard.object(forKey: FolioDefaults.fullWidth.key)
        defer {
            if let prevWide { UserDefaults.standard.set(prevWide, forKey: FolioDefaults.wideNotes.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.wideNotes.key) }
            if let prevFull { UserDefaults.standard.set(prevFull, forKey: FolioDefaults.fullWidth.key) }
            else { UserDefaults.standard.removeObject(forKey: FolioDefaults.fullWidth.key) }
        }

        let settings = AppSettings()
        settings.fullWidth = false
        let docA = URL(fileURLWithPath: "/tmp/folio-test-a.md")
        let docB = URL(fileURLWithPath: "/tmp/folio-test-b.md")
        settings.wideNotes = []

        #expect(!settings.isWide(for: docA))
        #expect(settings.columnWidth(for: docA) == settings.readableWidth)

        settings.toggleWide(for: docA)
        #expect(settings.isWide(for: docA))
        #expect(settings.columnWidth(for: docA) == .infinity)
        #expect(!settings.isWide(for: docB))
        #expect(settings.columnWidth(for: docB) == settings.readableWidth)

        settings.toggleWide(for: docA)
        #expect(!settings.isWide(for: docA))
    }
}
