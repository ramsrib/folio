import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @State private var expandedDirs: Set<URL> = []
    private enum SidebarMode: String { case tree, recent }
    @AppStorage(FolioDefaults.sidebarMode.key) private var sidebarMode: SidebarMode = .tree
    @AppStorage(FolioDefaults.showSidebar.key) private var showSidebar = true
    @AppStorage(FolioDefaults.sidebarWidth.key) private var sidebarWidth: Double = 280
    @State private var dragStartWidth: Double?
    @State private var filter = ""
    /// The filter field is collapsed by default — a permanently mounted TextField
    /// grabs first-responder at launch and competes with the palettes for focus.
    /// Revealed by the sidebar's magnifier icon, ⇧⌘K, or the command palette.
    @State private var showFilter = false
    @State private var vaultNameHovered = false
    @Environment(\.windowCoordinator) private var coordinator
    /// For manual double-click detection on the title bar (see `sidebarTitleArea`).
    @State private var lastTitleClick = Date.distantPast
    /// Which row the user clicked, so the reveal pass can tell a selection the
    /// sidebar made itself from one that arrived from elsewhere.
    @State private var clickedRow = ClickedRow()

    private let expandedKey = FolioDefaults.expandedByVault.key   // [vaultPath: [dirPath]]
    private var filterActive: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            // Divider drawn as an overlay on the title bar's bottom edge (not a
            // separate row) so it sits on the bar's own background — otherwise, in
            // the see-through Frosted window, that 1pt seam shows the desktop.
            titleBar
                .overlay(alignment: .bottom) { Divider() }
            HStack(spacing: 0) {
                if showSidebar {
                    sidebar.frame(width: CGFloat(sidebarWidth))
                    resizeDivider
                }
                DocumentPane()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)   // let the title-bar row reach the traffic-light line
        .background(WindowConfigurator(background: settings.nsWindowBackground,
                                       translucent: settings.windowIsTranslucent))
        .background { navigationShortcuts }
        .background { GestureMonitor(vault: vault, settings: settings, ui: ui) }   // trackpad swipe/pinch
        .onChange(of: ui.toggleSidebar) { withAnimation(.smooth(duration: 0.2)) { showSidebar.toggle() } }
        // Root-level: if the sidebar is hidden its subtree (and the reveal handler
        // in it) isn't mounted — show it first; the tree's onAppear finishes the job.
        .onChange(of: vault.sidebarRevealRequest) {
            if vault.sidebarRevealRequest != nil, !showSidebar {
                withAnimation(.smooth(duration: 0.2)) { showSidebar = true }
            }
        }
        // Handled at the root (not inside the sidebar subtree): when the sidebar is
        // hidden its views aren't mounted, so a handler there would never fire —
        // reveal the sidebar and the collapsed field first, then focus it once it
        // exists in the hierarchy.
        .onChange(of: ui.sidebarFilterFocus) {
            withAnimation(.smooth(duration: 0.2)) {
                if !showSidebar { showSidebar = true }
                showFilter = true
            }
        }
        // Reading mode consumes Esc globally (GestureMonitor) before any responder
        // sees it, so the filter field's own Esc handler only fires while writing.
        // This is the same pulse the find bar closes on.
        .onChange(of: ui.escapePulse) { if showFilter { clearFilter() } }
        .overlay { paletteOverlay }
        .animation(.easeOut(duration: 0.14), value: paletteShown)
        .onAppear {
            if vault.includeIgnoredFiles != settings.includeIgnoredFiles {
                vault.includeIgnoredFiles = settings.includeIgnoredFiles
                if vault.vaultURL != nil { vault.refresh() }
            }
        }
        .onChange(of: settings.includeIgnoredFiles) {
            vault.includeIgnoredFiles = settings.includeIgnoredFiles
            if vault.vaultURL != nil { vault.refresh() }
        }
    }

    // MARK: Command palettes — in-window overlays (not sheets), so there's no
    // sheet window to flash white on first present. A transparent backdrop
    // catches clicks outside the palette to dismiss it; Esc still works via each
    // palette's own onExitCommand.

    private var paletteShown: Bool { ui.anyPaletteShown }

    @ViewBuilder
    private var paletteOverlay: some View {
        if paletteShown {
            let isModal = ui.showSettings || ui.showShortcuts
            ZStack {
                Color.black.opacity(isModal ? 0.14 : 0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { ui.dismissPalettes() }
                Group {
                    if ui.showCommandPalette { CommandPaletteView() }
                    else if ui.showQuickSwitcher { QuickSwitcherView() }
                    else if ui.showSearch { SearchPaletteView() }
                    else if ui.showVaultSwitcher { VaultSwitcherView() }
                    else if ui.showTags { TagsView() }
                    else if ui.showShortcuts { ShortcutsView() }
                    else if ui.showSettings { SettingsView() }
                }
            }
            .transition(.opacity)
        }
    }

    /// Invisible buttons carrying the keyboard shortcuts that have no discoverable
    /// menu item of their own: ⌘O (quick switcher, alongside ⌘K), the ⌘⌥←/→ history
    /// combos (Back/Forward also live in the menu as ⌘[ / ⌘]), and ⌘1…⌘8 / ⌘9 tab
    /// access. Kept out of the menus so the menus stay tidy; documented in
    /// ShortcutsView instead. Mirrors EditorPane.findShortcuts.
    private var navigationShortcuts: some View {
        ZStack {
            Button("") { ui.showQuickSwitcher = true }.keyboardShortcut("o", modifiers: .command)
            Button("") { vault.goBack() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("") { vault.goForward() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            ForEach(1...8, id: \.self) { n in
                Button("") { vault.activateTab(n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
            Button("") { vault.activateLastTab() }.keyboardShortcut("9", modifiers: .command)
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }

    // MARK: Title bar — split into a sidebar title area + a content title area
    // (aligned with the columns below), filling the title-bar strip via
    // fullSizeContentView. Tabs live only in the content area and scroll.

    private var titleBar: some View {
        HStack(spacing: 0) {
            if showSidebar {
                sidebarTitleArea
                    .frame(width: CGFloat(sidebarWidth), height: WindowConfigurator.barHeight)
                    .background(sidebarBackdrop)
                Divider()
            }
            contentTitleArea
                .frame(maxWidth: .infinity, minHeight: WindowConfigurator.barHeight)
                .background(settings.topBarBackground)
        }
        .frame(height: WindowConfigurator.barHeight)
        // The custom title-bar strip is the window's (only) drag handle, like a
        // native toolbar. Buttons and the tab strip's own onDrag still win —
        // child interactions take precedence over this parent gesture.
        //
        // Zoom-on-double-click lives here now, covering the empty space beside
        // the tabs the way a native title bar does. It could not before: a
        // `count: 2` recognizer holds every click in its area for the
        // double-click interval, which delayed every tab click. Detecting the
        // double by timestamp has no such cost (ARCHITECTURE.md, trap 1).
        .onTapGesture {
            let now = Date()
            if now.timeIntervalSince(lastTitleClick) < NSEvent.doubleClickInterval {
                lastTitleClick = .distantPast
                titleBarDoubleClicked()
            } else {
                lastTitleClick = now
            }
        }
        .gesture(WindowDragGesture())
    }

    /// Perform the system-configured title-bar double-click action ("Double-click
    /// a window's title bar to…" in System Settings ▸ Desktop & Dock).
    private func titleBarDoubleClicked() {
        guard let window = NSApp.keyWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None":     break
        default:         window.performZoom(nil)   // "Fill"/"Zoom" — the default
        }
    }

    /// The sidebar's half of the title strip: traffic-light clearance on the left
    /// (the system draws them over this row), the filter/reload/toggle group on the
    /// right, drag area between.
    ///
    /// The vault name used to sit centred in here and no longer does — it could not
    /// win against two fixed tenants. It lives in `vaultNameRow` at the foot of the
    /// sidebar now, where it is the only tenant of its row.
    private var sidebarTitleArea: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            // Filter lives behind an icon (Finder-style), not a always-visible
            // field: a mounted TextField steals first-responder at launch and
            // fights the palettes for focus.
            Button {
                if showFilter { clearFilter() } else { ui.sidebarFilterFocus &+= 1 }
            } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("Filter Files (⇧⌘K)").accessibilityLabel("Filter files")
                .foregroundStyle(showFilter ? settings.selectionTint : Color.secondary)
                .disabled(vault.vaultURL == nil)
            Button { vault.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("Reload Repository (⇧⌘R)").accessibilityLabel("Reload repository")
                .disabled(vault.vaultURL == nil)
            toggleButton            // filter + reload + toggle pinned to the trailing edge
        }
        .padding(.trailing, 10)
        // Zoom-on-double-click is handled by the whole title strip (see titleBar).
    }

    /// The vault name, anchored at the foot of the sidebar (Obsidian's shape) with
    /// the whole column to itself.
    ///
    /// It sits here rather than up in the title strip because that row has two
    /// fixed tenants — 78pt of traffic lights, a 70pt control group — which left a
    /// name ~132pt at the default sidebar width, about fourteen characters, with
    /// neither gutter reclaimable. Putting it directly *under* the strip fixed the
    /// width but stranded the controls: a half-empty first row with its icons on
    /// the right, and the name alone on the left below them. At the foot it has
    /// full width and the strip reads as an ordinary toolbar again.
    ///
    /// Which vault you are in, and the ways out of it: the name switches vaults,
    /// `?` lists the shortcuts, the gear opens Settings. Obsidian's foot bar, and
    /// the pairing is what makes the row work — the name alone, pinned left, read
    /// as half a row; centred, it floated. With both ends occupied it simply looks
    /// like a footer.
    ///
    /// It also gives those two their first on-screen home; until now ⌘/ and ⌘, and
    /// the menu bar were the only ways in.
    ///
    /// The name keeps the spacer + priority shape of the old title-strip slot, so a
    /// long one truncates against the gear instead of pushing it off the edge.
    private var vaultNameRow: some View {
        HStack(spacing: 6) {
            vaultMenu.layoutPriority(1)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Button { ui.showShortcuts = true } label: { Image(systemName: "questionmark.circle") }
                    .help("Keyboard Shortcuts (⌘/)").accessibilityLabel("Keyboard shortcuts")
                Button { ui.showSettings = true } label: { Image(systemName: "gearshape") }
                    .help("Settings (⌘,)").accessibilityLabel("Settings")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 12)      // + the label's own 8pt → chevron at 20pt
        .padding(.trailing, 10)     // matches the title strip's icon group
        .padding(.vertical, 5)
    }

    /// The vault name, dropping a native menu of recent vaults (Obsidian's shape):
    /// anchored to the control you clicked, standard chrome, instant.
    ///
    /// Deliberately independent of ⇧⌘O's searchable palette rather than a route
    /// into it — a click on a named control and a global shortcut are different
    /// gestures, and each gets the presentation that suits it.
    private var vaultMenu: some View {
        Menu {
            if vault.git.worktrees.count > 1 {
                Section("Worktrees") {
                    ForEach(vault.git.worktrees) { wt in
                        Button {
                            coordinator?.open(VaultRef(wt.path))
                        } label: {
                            if wt.isCurrent {
                                Label(wt.displayName, systemImage: "checkmark")
                            } else {
                                Label(wt.displayName, systemImage: "arrow.triangle.branch")
                            }
                        }
                    }
                }
                Divider()
            }
            ForEach(vault.recentVaults.filter { FileManager.default.fileExists(atPath: $0.path) },
                    id: \.self) { url in
                Button {
                    coordinator?.open(VaultRef(url))
                } label: {
                    if url.standardizedFileURL.path == vault.vaultURL?.standardizedFileURL.path {
                        Label(url.lastPathComponent, systemImage: "checkmark")
                    } else {
                        Text(url.lastPathComponent)
                    }
                }
            }
            Divider()
            Button(settings.includeIgnoredFiles ? "Hide .gitignore’d Files" : "Include .gitignore’d Files") {
                settings.includeIgnoredFiles.toggle()
            }
            Button("Open Other Repository…") {
                if let url = VaultPicker.choose() { coordinator?.open(VaultRef(url)) }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Chevron first, Obsidian's order. It is what says the name is a
                // control, so it carries its own priority: never the part that
                // gets squeezed out when the name is too long for the bar.
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
                Text(vault.vaultURL?.lastPathComponent ?? "Folio")
                    .lineLimit(1).truncationMode(.tail)
                if let branch = vault.git.currentBranch {
                    Text(branch)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .lineLimit(1)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            // Full strength, not `.secondary`: muted was right when this was chrome
            // in the title bar, but at the foot it names the vault you are in.
            // Hover is carried by the pill behind it instead of by a colour shift.
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(vaultNameHovered ? Color.primary.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        // No `.fixedSize()`: it pins the label to its ideal width, which is what
        // let a long vault name overflow the gutters and run under the traffic
        // lights instead of truncating.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        // The name itself, not just the action: the row truncates a long one, and
        // this is how you read it back without dragging the sidebar wider.
        .help(vault.vaultURL.map { "\($0.lastPathComponent) · Switch Repository (⇧⌘O)" }
              ?? "Switch Repository (⇧⌘O)")
        .accessibilityLabel("Switch repository")
        .onHover { vaultNameHovered = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.12), value: vaultNameHovered)
    }

    private var contentTitleArea: some View {
        HStack(spacing: 8) {
            if !showSidebar { toggleButton }   // toggle relocates here when the sidebar is hidden
            historyChevrons
            TabBarView().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)   // tabs + trailing "+"
            actionButtons
        }
        .padding(.leading, showSidebar ? 12 : 78)   // clear traffic lights only when sidebar is off
        .padding(.trailing, 12)
    }

    /// ‹ › back/forward buttons next to the tabs; disabled when their stack is empty.
    private var historyChevrons: some View {
        HStack(spacing: 2) {
            Button { vault.goBack() } label: { Image(systemName: "chevron.left") }
                .help("Back (⌘[)").accessibilityLabel("Back").disabled(!vault.canGoBack)
            Button { vault.goForward() } label: { Image(systemName: "chevron.right") }
                .help("Forward (⌘])").accessibilityLabel("Forward").disabled(!vault.canGoForward)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 13, weight: .semibold))
    }

    /// Sidebar/backdrop fill: native vibrancy in the Frosted theme, otherwise the
    /// theme's sidebar tint (or clear → the window color shows through).
    @ViewBuilder private var sidebarBackdrop: some View {
        if settings.usesVibrantSidebar {
            VisualEffectView(material: .sidebar, blending: .behindWindow)
        } else {
            settings.sidebarBackground ?? Color.clear
        }
    }

    private var toggleButton: some View {
        Button { withAnimation(.smooth(duration: 0.2)) { showSidebar.toggle() } } label: {
            Image(systemName: "sidebar.leading")
        }
        .buttonStyle(.borderless)
        .help("Toggle Sidebar (⌘B)").accessibilityLabel("Toggle sidebar")
    }

    private var actionButtons: some View {
        let hasUncommitted = vault.selection.flatMap { vault.gitStatus(for: $0) } != nil
        let isMarkdownDoc = vault.selection != nil && vault.selection.map(VaultStore.isHTML) != true
        let noteIsWide = settings.isWide(for: vault.selection)
        return HStack(spacing: 3) {
            ToolbarDiffButton(
                active: ui.showDiff,
                hasUncommitted: hasUncommitted,
                tint: settings.selectionTint,
                disabled: !isMarkdownDoc
            ) {
                ui.showDiff.toggle()
            }

            ToolbarWideButton(
                isWide: noteIsWide,
                tint: settings.selectionTint,
                disabled: !isMarkdownDoc
            ) {
                if let sel = vault.selection { settings.toggleWide(for: sel) }
            }

            ToolbarIconButton(
                systemImage: "number",
                active: ui.showTags,
                tint: settings.selectionTint,
                help: "Browse Tags (⇧⌘Y)",
                accessibilityLabel: "Browse tags",
                disabled: vault.vaultURL == nil
            ) { ui.showTags = true }

            ToolbarIconButton(
                systemImage: "square.and.pencil",
                active: false,
                tint: settings.selectionTint,
                help: "Open in \(settings.externalEditor.label) (⌘E)",
                accessibilityLabel: "Open in external editor",
                disabled: vault.selection == nil || vault.isSelectionMissing
            ) {
                if let sel = vault.selection { settings.externalEditor.open(sel) }
            }
        }
    }

    private var resizeDivider: some View {
        Divider()
            .background(Color(nsColor: .windowBackgroundColor))   // opaque: the Frosted window is see-through
            .overlay(
                // AppKit-backed: a SwiftUI DragGesture here loses to the
                // movable-by-background window and drags the whole window.
                SidebarResizeHandle(
                    onDrag: { delta in
                        if dragStartWidth == nil { dragStartWidth = sidebarWidth }
                        sidebarWidth = min(max((dragStartWidth ?? sidebarWidth) + Double(delta), 200), 480)
                    },
                    onEnd: { dragStartWidth = nil })
                    .frame(width: 8)
            )
    }

    // MARK: Sidebar

    @ViewBuilder
    private var sidebar: some View {
        if vault.vaultURL == nil {
            ContentUnavailableView {
                Label("No vault open", systemImage: "folder.badge.questionmark")
            } description: {
                Text("Open a folder of Markdown notes to get started.")
            } actions: {
                Button("Open Vault…") { ui.showVaultSwitcher = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            VStack(spacing: 0) {
                sidebarModeBar
                if showFilter {
                    filterField
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if sidebarMode == .tree {
                    fileTree
                } else {
                    recentFilesList
                }
                Divider()
                vaultNameRow
            }
            .background(sidebarBackdrop)
            .onAppear { if !vault.tree.isEmpty { restoreExpansion() } }
            .onChange(of: vault.vaultURL) { clearFilter(); if !vault.tree.isEmpty { restoreExpansion() } }
            .onChange(of: vault.tree.isEmpty) { _, isEmpty in
                if !isEmpty { restoreExpansion() }
            }
        }
    }

    private var sidebarModeBar: some View {
        let dirtyCount = vault.changedFiles.count
        return HStack(spacing: 0) {
            sidebarModeButton("Files", icon: "folder", mode: .tree, badge: nil)
            sidebarModeButton("Recent", icon: "clock", mode: .recent, badge: dirtyCount > 0 ? dirtyCount : nil)
        }
        .padding(.horizontal, 10)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }

    private func sidebarModeButton(_ title: String, icon: String, mode: SidebarMode, badge: Int?) -> some View {
        let active = sidebarMode == mode
        return Button {
            withAnimation(.easeOut(duration: 0.14)) { sidebarMode = mode }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                if let badge {
                    Text("\(badge)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(active ? settings.selectionTint : .secondary)
                        .padding(.horizontal, 4.5).padding(.vertical, 0.5)
                        .background(active ? settings.selectionTint.opacity(0.14) : Color.primary.opacity(0.06),
                                    in: Capsule())
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .foregroundStyle(active ? Color.primary : Color.secondary)
            .overlay(alignment: .bottom) {
                if active {
                    Capsule()
                        .fill(settings.selectionTint)
                        .frame(height: 1.5)
                        .padding(.horizontal, 14)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var recentFilesList: some View {
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        func matchesFilter(_ f: MarkdownFile) -> Bool {
            words.isEmpty || words.allSatisfy {
                f.name.lowercased().contains($0) || f.relativePath.lowercased().contains($0)
            }
        }
        let changed = vault.changedFiles.filter(matchesFilter)
        let changedIDs = Set(changed.map(\.id))
        let recent = Array(
            vault.recentlyModifiedFiles
                .filter { !changedIDs.contains($0.id) && matchesFilter($0) }
                .prefix(100)
        )
        let dateGroups = Self.groupRecentFiles(recent)

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !changed.isEmpty {
                    recentSectionHeader("Uncommitted", count: changed.count, isFirst: true)
                    ForEach(changed) { file in recentRow(file) }
                }
                ForEach(Array(dateGroups.enumerated()), id: \.element.title) { idx, group in
                    recentSectionHeader(group.title, count: group.files.count, isFirst: changed.isEmpty && idx == 0)
                    ForEach(group.files) { file in recentRow(file) }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .background(ThinScrollers())
        .overlay {
            if changed.isEmpty && recent.isEmpty {
                ContentUnavailableView("No documents", systemImage: "clock",
                    description: Text(filterActive ? "No files match “\(filter)”." : "No Markdown or HTML files found."))
            }
        }
    }

    private func recentSectionHeader(_ title: String, count: Int, isFirst: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.55)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text("\(count)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 8)
        .padding(.top, isFirst ? 4 : 12)
        .padding(.bottom, 3)
    }

    private func recentRow(_ file: MarkdownFile) -> some View {
        let isSelected = vault.selection == file.id
        let status = vault.gitStatus(for: file.id)
        let folder = (file.relativePath as NSString).deletingLastPathComponent
        return Button {
            vault.select(file.id, inNewTab: cmdHeld)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: VaultStore.isHTML(file.url) ? "globe" : "doc.text")
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? settings.selectionTint : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !folder.isEmpty {
                        Text(folder)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if let status {
                    Text(status.badge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(status == .untracked ? Color.green : settings.selectionTint)
                }
                Text(Self.shortRelativeTime(file.modifiedAt))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? settings.selectionFill : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open in New Tab") { vault.select(file.id, inNewTab: true) }
            Button("Open in Editor") { settings.externalEditor.open(file.id) }
            Divider()
            Button("Copy Relative Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vault.relativePath(for: file.id), forType: .string)
            }
            Button("Copy Folio Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vault.folioLink(for: file.id), forType: .string)
            }
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.id]) }
        }
    }

    private static let monthDayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMM d"
        return df
    }()

    private static let monthYearFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMMM yyyy"
        return df
    }()

    /// Group recency-sorted files into scannable calendar buckets:
    /// Today, Yesterday, Last 7 Days, Last 30 Days, then Month Year.
    static func groupRecentFiles(
        _ files: [MarkdownFile],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [(title: String, files: [MarkdownFile])] {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOf7Days = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
        let startOf30Days = calendar.date(byAdding: .day, value: -30, to: startOfToday) ?? startOfToday

        var groups: [(title: String, files: [MarkdownFile])] = []
        var indexByTitle: [String: Int] = [:]

        for file in files {
            let d = file.modifiedAt
            let title: String
            if d >= startOfToday {
                title = "Today"
            } else if d >= startOfYesterday {
                title = "Yesterday"
            } else if d >= startOf7Days {
                title = "Last 7 Days"
            } else if d >= startOf30Days {
                title = "Last 30 Days"
            } else {
                title = monthYearFormatter.string(from: d)
            }
            if let idx = indexByTitle[title] {
                groups[idx].files.append(file)
            } else {
                indexByTitle[title] = groups.count
                groups.append((title: title, files: [file]))
            }
        }
        return groups
    }

    private static func shortRelativeTime(_ date: Date) -> String {
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 60 { return "now" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        if secs < 86400 * 7 { return "\(secs / 86400)d" }
        return monthDayFormatter.string(from: date)
    }

    /// Slim, calm filter field pinned above the tree. Substring-matches file names.
    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
            // Same NSTextView-not-NSTextField reasoning as the palettes (see
            // PaletteTextField): the shared field editor puts the caret and the
            // selection out of reach, so a themed field can't be an NSTextField.
            PaletteTextField(text: $filter, placeholder: "Filter", fontSize: 12,
                             focusToken: ui.sidebarFilterFocus,
                             onEscape: { clearFilter() })
                .frame(height: 17)
            if !filter.isEmpty {
                Button { clearFilter() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }

    // A plain ScrollView + LazyVStack (not List): SwiftUI's List draws an
    // uncustomizable blue context-menu highlight ring around the right-clicked row.
    // We already provide our own selection/hover backgrounds and row chrome, so
    // nothing is lost by dropping List.
    private var fileTree: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(visibleItems) { item in
                        SidebarRow(item: item, expanded: $expandedDirs,
                                   selected: vault.selection == item.node.id,
                                   forceExpanded: filterActive && item.node.isDirectory,
                                   // ⌘-click opens in a new tab (Obsidian/browser convention).
                                   onSelect: {
                                       clickedRow.record(item.node.id)
                                       vault.select(item.node.id, inNewTab: cmdHeld)
                                   },
                                   onOpenOwnTab: {
                                       clickedRow.record(item.node.id)
                                       vault.openInOwnTab(item.node.id)
                                   },
                                   onOpenInNewTab: {
                                       clickedRow.record(item.node.id)
                                       vault.select(item.node.id, inNewTab: true)
                                   },
                                   onToggle: { toggleDir(item.node.id) })
                            .id(item.node.id)          // reveal target for scroll-to
                            .padding(.horizontal, 6)
                    }
                }
                .padding(.vertical, 6)
            }
            .background(ThinScrollers())   // thin, auto-hiding overlay scroller
            .onChange(of: vault.selection) { revealSelection(proxy) }
            // Folder links in a note reveal the folder here instead of Finder.
            .onChange(of: vault.sidebarRevealRequest) { revealRequestedFolder(proxy) }
            .onChange(of: vault.tree.isEmpty) { _, isEmpty in
                guard !isEmpty else { return }
                restoreExpansion()
                if vault.sidebarRevealRequest != nil {
                    revealRequestedFolder(proxy)
                } else {
                    revealSelection(proxy)
                }
            }
            .onAppear {
                guard !vault.tree.isEmpty else { return }
                if vault.sidebarRevealRequest != nil {
                    revealRequestedFolder(proxy)
                } else {
                    revealSelection(proxy)
                }
            }
            .overlay {
                if vault.tree.isEmpty && !vault.isScanning {
                    ContentUnavailableView("No notes", systemImage: "doc.text",
                        description: Text("No Markdown files found in this folder."))
                } else if filterActive && visibleItems.isEmpty && !vault.isScanning {
                    ContentUnavailableView("No matches", systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("No file names match “\(filter)”."))
                }
            }
        }
    }

    /// Clear and fully collapse the filter (Esc, the ⨯ button, or the magnifier
    /// toggling off) — dismissing it always returns the field to hidden, so the
    /// sidebar never keeps an idle first-responder around.
    private func clearFilter() {
        filter = ""
        withAnimation(.smooth(duration: 0.2)) { showFilter = false }
    }

    // MARK: Tree flattening (respecting expansion)

    private var visibleItems: [SidebarItem] {
        // The filter matches word-wise: every whitespace-separated word must appear
        // somewhere in the file name (any order), so "migration strategy" finds
        // "migration-strategy.md". Kept substring-per-word (not fuzzy) on purpose —
        // a tree filter should narrow decisively, not keep loose subsequence hits.
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var rows: [SidebarItem] = []
        if words.isEmpty {
            func walk(_ nodes: [VaultNode], _ depth: Int) {
                for n in nodes {
                    rows.append(SidebarItem(node: n, depth: depth))
                    if n.isDirectory, expandedDirs.contains(n.id), let c = n.children { walk(c, depth + 1) }
                }
            }
            walk(vault.tree, 0)
        } else {
            appendFiltered(vault.tree, depth: 0, words: words, into: &rows)
        }
        return rows
    }

    /// Filtered flattening: keep files whose name contains every filter word, plus
    /// every ancestor folder on the path to them (shown regardless of expansion).
    @discardableResult
    private func appendFiltered(_ nodes: [VaultNode], depth: Int, words: [String],
                                into rows: inout [SidebarItem]) -> Bool {
        var any = false
        for n in nodes {
            if n.isDirectory, let c = n.children {
                var childRows: [SidebarItem] = []
                if appendFiltered(c, depth: depth + 1, words: words, into: &childRows) {
                    rows.append(SidebarItem(node: n, depth: depth))
                    rows.append(contentsOf: childRows)
                    any = true
                }
            } else if !n.isDirectory {
                let name = n.name.lowercased()
                if words.allSatisfy({ name.contains($0) }) {
                    rows.append(SidebarItem(node: n, depth: depth))
                    any = true
                }
            }
        }
        return any
    }

    private func toggleDir(_ id: URL) {
        if expandedDirs.contains(id) { expandedDirs.remove(id) } else { expandedDirs.insert(id) }
        persistExpansion()
    }

    /// Whether ⌘ is down during the current event (used to route clicks to a new tab).
    private var cmdHeld: Bool { NSApp.currentEvent?.modifierFlags.contains(.command) ?? false }

    // MARK: Reveal + persist expansion

    /// Expand every ancestor folder of the current selection and scroll to its row.
    /// Ancestors are expanded even while a filter is active — otherwise clearing
    /// the filter would leave the just-selected note hidden in a collapsed folder;
    /// only the scroll is skipped (the filtered list is already flat).
    private func revealSelection(_ proxy: ScrollViewProxy) {
        // Consume the click marker before any early return, so a click whose
        // selection change never arrives can't leave a token behind.
        let clickedThisRow = clickedRow.consume(vault.selection)
        guard let sel = vault.selection, !vault.tree.isEmpty else { return }
        for dir in ancestors(of: sel) { expandedDirs.insert(dir) }
        persistExpansion()
        guard !filterActive else { return }
        // A row you just clicked is by definition on screen; re-centering it
        // yanks the list out from under the cursor. Only reveal selections that
        // came from somewhere else (⌘K, tabs, back/forward, a note link).
        guard !clickedThisRow else { return }
        // Scroll after the newly-expanded rows exist in the lazy stack. Not
        // animated: this fires on every tab switch, and an animated sidebar
        // scroll compounding with the content swap read as switch lag.
        DispatchQueue.main.async { proxy.scrollTo(sel, anchor: .center) }
    }

    /// Reveal a folder a Markdown link pointed at: expand its ancestors and the
    /// folder itself, scroll its row into view, and consume the request. Split
    /// from `revealSelection` because the target is a directory, not a note.
    private func revealRequestedFolder(_ proxy: ScrollViewProxy) {
        guard let target = vault.sidebarRevealRequest else { return }
        vault.sidebarRevealRequest = nil
        clearFilter()                                    // the filtered flat list hides folders
        for dir in ancestors(of: target) { expandedDirs.insert(dir) }
        expandedDirs.insert(target)                      // show its contents, not just its row
        persistExpansion()
        DispatchQueue.main.async { proxy.scrollTo(target, anchor: .center) }
    }

    /// Directory node IDs on the path from a tree root down to `target` — taken from
    /// the actual tree nodes so they match the URLs `expandedDirs` is tested against.
    private func ancestors(of target: URL) -> [URL] {
        var result: [URL] = []
        func walk(_ nodes: [VaultNode]) {
            for n in nodes where n.isDirectory {
                if target.path.hasPrefix(n.id.path + "/") {
                    result.append(n.id)
                    if let c = n.children { walk(c) }
                    return
                }
            }
        }
        walk(vault.tree)
        return result
    }

    private func allDirNodeIDs(_ nodes: [VaultNode]) -> [URL] {
        var out: [URL] = []
        for n in nodes where n.isDirectory {
            out.append(n.id)
            if let c = n.children { out.append(contentsOf: allDirNodeIDs(c)) }
        }
        return out
    }

    private func restoreExpansion() {
        guard let root = vault.vaultURL else { expandedDirs = []; return }
        let saved = Set((UserDefaults.standard.dictionary(forKey: expandedKey) as? [String: [String]])?[root.path] ?? [])
        // Match saved paths back to actual tree-node URLs so Set membership (which
        // the flattener tests with node.id) lines up exactly.
        expandedDirs = Set(allDirNodeIDs(vault.tree).filter { saved.contains($0.path) })
    }

    private func persistExpansion() {
        guard let root = vault.vaultURL, !vault.tree.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: expandedKey) as? [String: [String]] ?? [:]
        all[root.path] = expandedDirs.map(\.path)
        UserDefaults.standard.set(all, forKey: expandedKey)
    }
}

/// Which sidebar row the user just clicked, so `revealSelection` can tell a
/// selection the sidebar made itself from one that arrived from elsewhere.
///
/// A reference box, not `@State` of its own: the reveal pass reads it during the
/// very view update that the click provoked, so the value has to be visible
/// immediately rather than on the next render.
private final class ClickedRow {
    private var id: URL?
    private var at = Date.distantPast

    func record(_ url: URL) { id = url; at = Date() }

    /// Whether `selection` is the row that was just clicked — always clearing the
    /// marker, whatever the answer.
    ///
    /// The freshness window is what makes this safe. A click can set the marker
    /// without ever producing a selection change (clicking the note that is
    /// already selected, which `VaultStore.select` drops as a duplicate), and the
    /// reveal pass is only mounted while the sidebar is showing. Without the
    /// window such a marker would sit there and swallow the *next* genuine
    /// reveal. The reveal runs in the same run-loop turn as the click, so
    /// anything older than a moment is by definition not from this one.
    func consume(_ selection: URL?) -> Bool {
        defer { id = nil }
        guard let selection, id == selection else { return false }
        return Date().timeIntervalSince(at) < 1
    }
}


/// Uniform, Apple-native title-bar icon button with subtle hover fill.
private struct ToolbarDiffButton: View {
    let active: Bool
    let hasUncommitted: Bool
    let tint: Color
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "plusminus")
                    .font(.system(size: 11, weight: .medium))
                Text("Diff")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(active ? tint : Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                active ? tint.opacity(0.14) : (hovered ? Color.primary.opacity(0.07) : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(alignment: .topTrailing) {
                if hasUncommitted && !active {
                    Circle()
                        .fill(tint)
                        .frame(width: 5, height: 5)
                        .offset(x: -2.5, y: 2.5)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover { hovered = $0 }
        .help("Compare Changes (⌘D)")
        .accessibilityLabel("Compare changes")
    }
}

/// Clean two-arrow horizontal expand/collapse icon (`← →` / `→ ←`) with no
/// center divider bar so it reads unmistakably as page width rather than split-pane.
private struct ToolbarWideButton: View {
    let isWide: Bool
    let tint: Color
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            WideArrowsShape(inward: isWide)
                .stroke(isWide ? tint : Color.secondary,
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
                .frame(width: 14, height: 10)
                .frame(width: 26, height: 24)
                .background(
                    isWide ? tint.opacity(0.14) : (hovered ? Color.primary.opacity(0.07) : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover { hovered = $0 }
        .help(isWide ? "Standard Width for This Page (⇧⌘L)" : "Wide Layout for This Page (⇧⌘L)")
        .accessibilityLabel(isWide ? "Standard width" : "Wide layout")
    }
}

private struct WideArrowsShape: Shape {
    let inward: Bool

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let midY = rect.midY
        let head: CGFloat = 2.8
        let gap: CGFloat = 1.6
        let midX = rect.midX

        if !inward {
            // Left outward arrow: ←
            p.move(to: CGPoint(x: midX - gap, y: midY))
            p.addLine(to: CGPoint(x: rect.minX + 0.5, y: midY))
            p.move(to: CGPoint(x: rect.minX + 0.5 + head, y: midY - head))
            p.addLine(to: CGPoint(x: rect.minX + 0.5, y: midY))
            p.addLine(to: CGPoint(x: rect.minX + 0.5 + head, y: midY + head))
            // Right outward arrow: →
            p.move(to: CGPoint(x: midX + gap, y: midY))
            p.addLine(to: CGPoint(x: rect.maxX - 0.5, y: midY))
            p.move(to: CGPoint(x: rect.maxX - 0.5 - head, y: midY - head))
            p.addLine(to: CGPoint(x: rect.maxX - 0.5, y: midY))
            p.addLine(to: CGPoint(x: rect.maxX - 0.5 - head, y: midY + head))
        } else {
            // Left inward arrow: →
            p.move(to: CGPoint(x: rect.minX + 0.5, y: midY))
            p.addLine(to: CGPoint(x: midX - gap, y: midY))
            p.move(to: CGPoint(x: midX - gap - head, y: midY - head))
            p.addLine(to: CGPoint(x: midX - gap, y: midY))
            p.addLine(to: CGPoint(x: midX - gap - head, y: midY + head))
            // Right inward arrow: ←
            p.move(to: CGPoint(x: rect.maxX - 0.5, y: midY))
            p.addLine(to: CGPoint(x: midX + gap, y: midY))
            p.move(to: CGPoint(x: midX + gap + head, y: midY - head))
            p.addLine(to: CGPoint(x: midX + gap, y: midY))
            p.addLine(to: CGPoint(x: midX + gap + head, y: midY + head))
        }
        return p
    }
}

private struct ToolbarIconButton: View {
    let systemImage: String
    let active: Bool
    let tint: Color
    let help: String
    let accessibilityLabel: String
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? tint : Color.secondary)
                .frame(width: 26, height: 24)
                .background(
                    active ? tint.opacity(0.14) : (hovered ? Color.primary.opacity(0.07) : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}
