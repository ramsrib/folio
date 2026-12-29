import Foundation

/// The app's defaults keys. Paths inside the per-vault dictionaries are data.
enum FolioDefaults: String, CaseIterable {
    case activeByVault = "active_by_vault"
    case bodyFontSize = "body_font_size"
    case didMigrateSingleVault = "did_migrate_single_vault"
    case expandedByVault = "expanded_by_vault"
    case externalEditor = "external_editor"
    case fontSmoothing = "font_smoothing"
    case fullWidth = "full_width"
    case includeIgnoredFiles = "include_ignored_files"
    case lineBreaks = "line_breaks"
    case loadRemoteImages = "load_remote_images"
    case openVaults = "open_vaults"
    case preserveLineBreaks = "preserve_line_breaks"
    case readableWidth = "readable_width"
    case readingFont = "reading_font"
    case recentVaults = "recent_vaults"
    case recentsByVault = "recents_by_vault"
    case showInlineTitle = "show_inline_title"
    case showSidebar = "show_sidebar"
    case sidebarMode = "sidebar_mode"
    case sidebarWidth = "sidebar_width"
    case tabsByVault = "tabs_by_vault"
    case theme
    case vaultBookmark = "vault_bookmark"
    case vaultPath = "vault_path"
    case wideNotes = "wide_notes"
    case windowFramesByVault = "window_frames_by_vault"

    var key: String { "folio." + rawValue }

    /// Each legacy value is consumed once. An existing new value wins, even
    /// when it is false or empty.
    static func migrate(in defaults: UserDefaults = .standard) {
        for setting in allCases where setting != .windowFramesByVault {
            let words = setting.rawValue.split(separator: "_")
            guard words.count > 1 else { continue }
            let oldKey = "folio." + words[0] + words.dropFirst().map { $0.capitalized }.joined()
            guard let oldValue = defaults.object(forKey: oldKey) else { continue }
            if defaults.object(forKey: setting.key) == nil { defaults.set(oldValue, forKey: setting.key) }
            defaults.removeObject(forKey: oldKey)
        }

        let prefix = "folio.windowFrame:"
        let oldFrames = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(prefix) }
        guard !oldFrames.isEmpty else { return }
        let key = Self.windowFramesByVault.key
        var frames = defaults.dictionary(forKey: key) ?? [:]
        for (oldKey, frame) in oldFrames {
            let path = String(oldKey.dropFirst(prefix.count))
            if frames[path] == nil { frames[path] = frame }
        }
        defaults.set(frames, forKey: key)
        for oldKey in oldFrames.keys { defaults.removeObject(forKey: oldKey) }
    }
}
