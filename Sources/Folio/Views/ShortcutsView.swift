import SwiftUI

/// ⌘/ — Keyboard shortcuts reference styled in Folio's quiet, borderless editorial
/// chrome: live filter header, single-cap Apple-order chords, distinct key sequences,
/// aligned margins, and a clean footer so rows never slice off against the bottom edge.
struct ShortcutsView: View {
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @State private var query = ""
    @State private var closeHovered = false

    private enum KeyToken: Hashable {
        case chord(String)   // e.g. "⇧⌘C", "⌥⌘←", "⌃F" (one cap)
        case sep(String)     // "/", "…", "then"
    }

    private struct Item: Identifiable {
        let id: String
        let label: String
        let tokens: [KeyToken]
        let searchTerms: String

        init(_ label: String, keys: [KeyToken], extra: String = "") {
            self.id = label
            self.label = label
            self.tokens = keys
            let rawKeys = keys.compactMap {
                if case .chord(let s) = $0 { return s } else { return nil }
            }.joined(separator: " ")
            self.searchTerms = "\(label) \(rawKeys) \(extra)".lowercased()
        }
    }

    private struct Group: Identifiable {
        let id: String
        let title: String
        let column: Int // 0 = left, 1 = right
        let items: [Item]

        init(_ title: String, column: Int, items: [Item]) {
            self.id = title
            self.title = title
            self.column = column
            self.items = items
        }
    }

    private static let allGroups: [Group] = [
        // Left column
        Group("Review & View", column: 0, items: [
            Item("Toggle sidebar", keys: [.chord("⌘B")]),
            Item("Toggle inline diff", keys: [.chord("⌘D")], extra: "git changes"),
            Item("Toggle wide layout", keys: [.chord("⇧⌘L")], extra: "full width page"),
            Item("Copy quote with reference", keys: [.chord("⇧⌘C")], extra: "citation line"),
            Item("Open in external editor", keys: [.chord("⌘E")], extra: "cursor vscode zed"),
            Item("Bigger / smaller text", keys: [.chord("⌘+"), .sep("/"), .chord("⌘−")], extra: "zoom font"),
            Item("Reset text size", keys: [.chord("⌘0")], extra: "zoom font"),
        ]),
        Group("Search & Navigation", column: 0, items: [
            Item("Quick switcher", keys: [.chord("⌘O"), .sep("/"), .chord("⌘K")], extra: "open file"),
            Item("Search in repository", keys: [.chord("⇧⌘F")], extra: "grep content"),
            Item("Filter files in sidebar", keys: [.chord("⇧⌘K")]),
            Item("Command palette", keys: [.chord("⌘P")]),
            Item("Browse tags", keys: [.chord("⇧⌘Y")]),
            Item("Back", keys: [.chord("⌘["), .sep("/"), .chord("⌥⌘←")]),
            Item("Forward", keys: [.chord("⌘]"), .sep("/"), .chord("⌥⌘→")]),
        ]),
        Group("Find in Page", column: 0, items: [
            Item("Find in page", keys: [.chord("⌘F")]),
            Item("Next match", keys: [.chord("↩"), .sep("/"), .chord("⌘G")]),
            Item("Previous match", keys: [.chord("⇧⌘G")]),
            Item("Close find bar", keys: [.chord("esc")]),
        ]),
        Group("Quick Switcher", column: 0, items: [
            Item("Open selection", keys: [.chord("↩")]),
            Item("Open in new tab", keys: [.chord("⌘↩")]),
            Item("Jump to heading", keys: [.chord("#")], extra: "outline"),
        ]),

        // Right column
        Group("Reading (Vim)", column: 1, items: [
            Item("Scroll down / up", keys: [.chord("j"), .sep("/"), .chord("k")]),
            Item("Scroll left / right", keys: [.chord("h"), .sep("/"), .chord("l")], extra: "table horizontal"),
            Item("Half-page down / up", keys: [.chord("d"), .sep("/"), .chord("u")], extra: "ctrl d u"),
            Item("Page down", keys: [.chord("⌃F"), .sep("/"), .chord("Space")]),
            Item("Page up", keys: [.chord("⌃B"), .sep("/"), .chord("⇧Space")]),
            Item("Jump to top", keys: [.chord("g"), .sep("then"), .chord("g")]),
            Item("Jump to bottom", keys: [.chord("G")]),
        ]),
        Group("Tabs", column: 1, items: [
            Item("Close tab", keys: [.chord("⌘W")]),
            Item("Reopen closed tab", keys: [.chord("⇧⌘T")]),
            Item("Next tab", keys: [.chord("⌃⇥")]),
            Item("Previous tab", keys: [.chord("⌃⇧⇥")]),
            Item("Go to tab 1–8", keys: [.chord("⌘1"), .sep("…"), .chord("⌘8")]),
            Item("Go to last tab", keys: [.chord("⌘9")]),
        ]),
        Group("Repository & Windows", column: 1, items: [
            Item("Switch repository", keys: [.chord("⇧⌘O")], extra: "worktree"),
            Item("Open folder", keys: [.chord("⌥⌘O")]),
            Item("New window", keys: [.chord("⌥⌘N")]),
            Item("Reload repository", keys: [.chord("⇧⌘R")]),
        ]),
        Group("Trackpad & Help", column: 1, items: [
            Item("Back / forward", keys: [.chord("2-finger ←→")], extra: "swipe gesture"),
            Item("Zoom text", keys: [.chord("pinch")], extra: "gesture"),
            Item("Keyboard shortcuts", keys: [.chord("⌘/")]),
            Item("Settings", keys: [.chord("⌘,")]),
            Item("Close overlay", keys: [.chord("esc")]),
        ]),
    ]

    private var filteredGroups: [Group] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Self.allGroups }
        return Self.allGroups.compactMap { group in
            let titleMatches = terms.allSatisfy { group.title.lowercased().contains($0) }
            let items = titleMatches ? group.items : group.items.filter { item in
                terms.allSatisfy { item.searchTerms.contains($0) || group.title.lowercased().contains($0) }
            }
            guard !items.isEmpty else { return nil }
            return Group(group.title, column: group.column, items: items)
        }
    }

    private var visibleCount: Int {
        filteredGroups.reduce(0) { $0 + $1.items.count }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.55)
            content
            Divider().opacity(0.55)
            PaletteFooter(
                hints: [("esc", query.isEmpty ? "close" : "clear filter")],
                trailing: "\(visibleCount) \(visibleCount == 1 ? "shortcut" : "shortcuts")"
            )
        }
        .frame(width: 740, height: 580)
        .paletteSurface()
        .onExitCommand { handleEscape() }
    }

    // MARK: - Header (exact 24pt inset matching body)

    private var header: some View {
        HStack(spacing: 10) {
            Text("Keyboard Shortcuts")
                .font(.system(size: 16.5, weight: .semibold))
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                PaletteTextField(
                    text: $query,
                    placeholder: "Filter…",
                    fontSize: 13,
                    onEscape: { handleEscape() }
                )
                .frame(width: 165, height: 19)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))

            Button { ui.showShortcuts = false } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(closeHovered ? .primary : .secondary)
                    .frame(width: 28, height: 28)
                    .background(closeHovered ? Color.primary.opacity(0.08) : .clear, in: Circle())
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .help("Close (Esc)")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    // MARK: - Two-Column Borderless Layout

    @ViewBuilder
    private var content: some View {
        let groups = filteredGroups
        if groups.isEmpty {
            VStack(spacing: 6) {
                Text("No shortcuts match “\(query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let left = groups.filter { $0.column == 0 }
            let right = groups.filter { $0.column == 1 }
            ScrollView {
                HStack(alignment: .top, spacing: 28) {
                    if !left.isEmpty {
                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(left) { section($0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !right.isEmpty {
                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(right) { section($0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 26)
            }
            .background(ThinScrollers())
        }
    }

    private func section(_ group: Group) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(group.title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)

            Divider().opacity(0.45)

            ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                HStack(spacing: 8) {
                    Text(item.label)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    keyCombo(item.tokens)
                }
                .padding(.vertical, 6)
                if idx < group.items.count - 1 {
                    Divider().opacity(0.22)
                }
            }
        }
    }

    private func keyCombo(_ tokens: [KeyToken]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                switch token {
                case .chord(let text):
                    PaletteKeycap(text: text)
                case .sep(let sym):
                    Text(sym)
                        .font(.system(size: sym == "then" ? 10 : 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 1)
                }
            }
        }
    }

    private func handleEscape() {
        if !query.isEmpty {
            query = ""
        } else {
            ui.showShortcuts = false
        }
    }
}
