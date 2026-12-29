import SwiftUI
import AppKit

struct AppCommand: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String?
    let run: () -> Void
}

extension Notification.Name {
    static let folioFindInPage = Notification.Name("folioFindInPage")
}

/// ⌘P — fuzzy command palette, styled as a floating rounded palette. The registry
/// below is the single source of truth for runnable commands; it must stay in sync
/// with the menus in `FolioApp.swift` (every menu action should have a command here,
/// and shortcut strings should match). Matching + highlighting use the shared
/// `FuzzyMatch`, same as the quick switcher.
struct CommandPaletteView: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.windowCoordinator) private var coordinator
    @State private var query = ""
    @State private var selected = 0

    /// Every command the app exposes. Selection-dependent entries (Reveal, Copy
    /// Path, Trash, Close Tab) appear only when a note is open; recent vaults expand
    /// into "Switch Vault:" rows; themes into "Set Theme:" rows.
    /// Split out of the row body: inlined, the type-checker times out on it.
    private func title(_ entry: (cmd: AppCommand, match: FuzzyMatch.Result?)) -> AttributedString {
        FuzzyMatch.highlighted(entry.cmd.title, entry.match, tint: settings.selectionTint)
    }

    private var commands: [AppCommand] {
        Self.commands(vault: vault, ui: ui, settings: settings, coordinator: coordinator)
    }

    static func commands(vault: VaultStore, ui: UIState, settings: AppSettings,
                         coordinator: WindowCoordinator?) -> [AppCommand] {
        var c: [AppCommand] = [
            AppCommand(title: "New Window", subtitle: "⌥⌘N") { coordinator?.openEmptyWindow() },
            AppCommand(title: "Open Folder as Repository…", subtitle: "⌥⌘O") {
                if let coordinator, let url = VaultPicker.choose() { coordinator.open(VaultRef(url)) }
            },
            AppCommand(title: "Switch Repository…", subtitle: "⇧⌘O") { ui.showVaultSwitcher = true },
        ]
        for url in vault.recentVaults where url != vault.vaultURL {
            c.append(AppCommand(title: "Open Repository: \(url.lastPathComponent)", subtitle: nil) { coordinator?.open(VaultRef(url)) })
        }
        if vault.git.worktrees.count > 1 {
            for wt in vault.git.worktrees where !wt.isCurrent {
                c.append(AppCommand(title: "Switch Worktree: \(wt.displayName)", subtitle: wt.path.lastPathComponent) {
                    coordinator?.open(VaultRef(wt.path))
                })
            }
        }
        c.append(AppCommand(title: "Include .gitignore’d Files",
                            subtitle: settings.includeIgnoredFiles ? "On" : "Off") {
            settings.includeIgnoredFiles.toggle()
        })
        c.append(AppCommand(title: "Reload Repository", subtitle: "⇧⌘R") { vault.refresh() })
        if let sel = vault.selection {
            c.append(AppCommand(title: "Close Tab", subtitle: "⌘W") { vault.closeTab(sel) })
            if !vault.isSelectionMissing || !vault.content.isEmpty {
                c.append(AppCommand(title: "Find in Page", subtitle: "⌘F") {
                    NotificationCenter.default.post(name: .folioFindInPage, object: ui)
                })
            }
        }
        c.append(AppCommand(title: "Reopen Closed Tab", subtitle: "⇧⌘T") { vault.reopenClosedTab() })
        c.append(AppCommand(title: "Next Tab", subtitle: "⌃⇥") { vault.cycleTab(1) })
        c.append(AppCommand(title: "Previous Tab", subtitle: "⌃⇧⇥") { vault.cycleTab(-1) })
        c.append(AppCommand(title: "Back", subtitle: "⌘[") { vault.goBack() })
        c.append(AppCommand(title: "Forward", subtitle: "⌘]") { vault.goForward() })
        c.append(AppCommand(title: "Toggle Sidebar", subtitle: "⌘B") { ui.toggleSidebar &+= 1 })
        if let sel = vault.selection, !vault.isSelectionMissing {
            c.append(AppCommand(title: "Open in Editor", subtitle: "⌘E") {
                settings.externalEditor.open(sel)
            })
        }
        if let sel = vault.selection {
            c.append(AppCommand(title: ui.showDiff ? "Hide Inline Diff" : "Show Inline Diff", subtitle: "⌘D") {
                ui.showDiff.toggle()
            })
            if !VaultStore.isHTML(sel) {
                c.append(AppCommand(
                    title: settings.isWide(for: sel) ? "Standard Width for This Page" : "Wide Layout for This Page",
                    subtitle: "⇧⌘L"
                ) {
                    settings.toggleWide(for: sel)
                })
            }
            c.append(AppCommand(title: "Copy Quote with Reference", subtitle: "⇧⌘C") {
                ui.copyReferencePulse &+= 1
            })
        }
        c.append(AppCommand(title: "Search Files…", subtitle: "⌘K") { ui.showQuickSwitcher = true })
        c.append(AppCommand(title: "Search in Repository…", subtitle: "⇧⌘F") { ui.showSearch = true })
        c.append(AppCommand(title: "Browse Tags", subtitle: "⇧⌘Y") { ui.showTags = true })
        c.append(AppCommand(title: "Filter Files", subtitle: "⇧⌘K") { ui.sidebarFilterFocus &+= 1 })
        for theme in AppTheme.allCases {
            c.append(AppCommand(title: "Set Theme: \(theme.label)", subtitle: nil) { settings.theme = theme })
        }
        c.append(AppCommand(title: "Bigger Text", subtitle: "⌘+") { settings.biggerText() })
        c.append(AppCommand(title: "Smaller Text", subtitle: "⌘−") { settings.smallerText() })
        c.append(AppCommand(title: "Reset Text Size", subtitle: "⌘0") { settings.resetTextSize() })
        if let sel = vault.selection {
            c.append(AppCommand(title: "Reveal in Finder", subtitle: nil) {
                NSWorkspace.shared.activateFileViewerSelecting([sel]) })
            c.append(AppCommand(title: "Copy Relative Path", subtitle: nil) { [vault] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vault.relativePath(for: sel), forType: .string) })
            c.append(AppCommand(title: "Copy Absolute Path", subtitle: nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sel.path, forType: .string) })
            c.append(AppCommand(title: "Copy Wikilink", subtitle: nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("[[\((sel.lastPathComponent as NSString).deletingPathExtension)]]", forType: .string) })
            c.append(AppCommand(title: "Copy Folio Link", subtitle: nil) { [vault] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vault.folioLink(for: sel), forType: .string) })
        }
        if vault.selection != nil {
            // Info-as-command (Obsidian keeps this in a status bar; Folio has no
            // status bar by design). Searchable as "word"/"count"; ↵ copies it.
            let words = vault.content.split(omittingEmptySubsequences: true,
                                            whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            let mins = max(1, Int((Double(words) / 220).rounded()))
            let summary = "\(words) words · \(vault.content.count) characters · ~\(mins) min read"
            c.append(AppCommand(title: "Word Count: \(summary)", subtitle: nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary, forType: .string)
            })
        }
        c.append(AppCommand(title: "Settings…", subtitle: "⌘,") { ui.showSettings = true })
        c.append(AppCommand(title: "Keyboard Shortcuts", subtitle: "⌘/") { ui.showShortcuts = true })
        return c
    }

    /// Fuzzy-ranked commands; empty query keeps registry order.
    private var results: [(cmd: AppCommand, match: FuzzyMatch.Result?)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return commands.map { ($0, nil) } }
        return commands
            .compactMap { cmd -> (AppCommand, FuzzyMatch.Result)? in
                guard let m = FuzzyMatch.match(query: q, in: cmd.title) else { return nil }
                return (cmd, m)
            }
            .sorted { $0.1.score > $1.1.score }
            .map { ($0.0, $0.1) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "command")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                PaletteTextField(text: $query, placeholder: "Run a command…",
                                 onSubmit: { _ in runSelected() },
                                 onMoveUp: { move(-1) }, onMoveDown: { move(1) })
                    .frame(height: 22)
                    .onChange(of: query) { selected = 0 }
            }
            .padding(16)
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.cmd.id) { idx, entry in
                            row(idx, entry)
                        }
                    }
                    .padding(8)
                }
                .background(ThinScrollers())
                .animation(.easeOut(duration: 0.12), value: selected)
                .onChange(of: selected) { proxy.scrollTo(selected, anchor: .center) }
            }
            Divider().opacity(0.6)
            PaletteFooter(hints: [("↩", "run"), ("esc", "close")])
        }
        .frame(width: 620, height: 460)
        .paletteSurface()
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { runSelected(); return .handled }
        .onExitCommand { ui.showCommandPalette = false }
    }

    /// One result row. Extracted from `body` rather than inlined: the whole view
    /// is a single expression, and it sits right at the type-checker's limit.
    @ViewBuilder
    private func row(_ idx: Int, _ entry: (cmd: AppCommand, match: FuzzyMatch.Result?)) -> some View {
        HStack(spacing: 8) {
            Text(title(entry))
                .font(.system(size: 13))
            Spacer()
            if let s = entry.cmd.subtitle {
                if s == "On" || s == "Off" {
                    Text(s)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(s == "On" ? settings.selectionTint : .secondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(s == "On" ? settings.selectionFill : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    PaletteKeycap(text: s)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(idx == selected ? settings.selectionFill : .clear)
        )
        .contentShape(Rectangle())
        .id(idx)
        .onTapGesture { run(entry.cmd) }
    }

    /// Emphasize the fuzzy-matched characters (bold + accent).

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selected = min(max(selected + delta, 0), results.count - 1)
    }

    private func runSelected() {
        guard results.indices.contains(selected) else { return }
        run(results[selected].cmd)
    }

    private func run(_ cmd: AppCommand) {
        ui.showCommandPalette = false
        cmd.run()
    }
}
