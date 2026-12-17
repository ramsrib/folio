import SwiftUI

/// ⇧⌘F — vault-wide content search. Results are grouped per file (a file-name
/// header + up to a few matched-line snippets); ↑↓ walk the snippet rows across
/// groups, ↵ opens the note and lands the find bar on that exact occurrence,
/// ⌘↵ opens it in a new tab, Esc closes.
struct SearchPaletteView: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var model = ContentSearchModel()
    @State private var query = ""
    @State private var selected = 0        // flat index across all snippet rows
    @State private var scope: SearchScope = .all

    private enum SearchScope: String, CaseIterable, Identifiable {
        case all, changed, docs
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all:     return "All"
            case .changed: return "Changed"
            case .docs:    return "docs/"
            }
        }
    }

    private var hasDocsFolder: Bool {
        vault.files.contains { $0.relativePath.hasPrefix("docs/") }
    }

    private var scopedFiles: [MarkdownFile] {
        let mdOnly = vault.files.filter { VaultStore.isMarkdown($0.url) }
        switch scope {
        case .all:     return mdOnly
        case .changed: return mdOnly.filter { vault.git.fileStatuses[$0.relativePath] != nil }
        case .docs:    return mdOnly.filter { $0.relativePath.hasPrefix("docs/") }
        }
    }

    // Flattened, renderable structure: a header per file followed by its snippet
    // rows; snippet rows carry their flat index for selection + scroll targeting.
    private enum Element: Identifiable {
        case header(ContentSearchModel.FileResult)
        case snippet(file: MarkdownFile, snippet: ContentSearchModel.Snippet, flat: Int)
        var id: String {
            switch self {
            case .header(let fr):            return "h:" + fr.file.id.path
            case .snippet(_, let s, _):      return "s:\(s.id)"
            }
        }
    }

    private var elements: [Element] {
        var out: [Element] = []
        var flat = 0
        for fr in model.results {
            out.append(.header(fr))
            for s in fr.snippets { out.append(.snippet(file: fr.file, snippet: s, flat: flat)); flat += 1 }
        }
        return out
    }

    private var hitCount: Int { model.results.reduce(0) { $0 + $1.snippets.count } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                PaletteTextField(text: $query, placeholder: "Search in repository…",
                                 onSubmit: { handleSubmit($0) },
                                 onMoveUp: { move(-1) }, onMoveDown: { move(1) })
                    .frame(height: 22)
                    .onChange(of: query) { runSearch() }
                if model.isSearching { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            HStack(spacing: 6) {
                ForEach(SearchScope.allCases.filter { s in
                    if s == .changed { return vault.git.isGitRepo && !vault.changedFiles.isEmpty }
                    if s == .docs { return hasDocsFolder }
                    return true
                }) { option in
                    let active = scope == option
                    Button {
                        scope = option
                        runSearch()
                    } label: {
                        Text(option.label)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(active ? settings.selectionFill : Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .foregroundStyle(active ? settings.selectionTint : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(elements) { element in
                            elementView(element)
                        }
                    }
                    .padding(8)
                }
                .background(ThinScrollers())
                .animation(.easeOut(duration: 0.12), value: selected)
                .onChange(of: selected) { proxy.scrollTo(selected, anchor: .center) }
                .overlay { emptyState }
            }
            Divider().opacity(0.6)
            PaletteFooter(
                hints: [("↩", "open"), ("⌘↩", "new tab"), ("\"…\"", "exact phrase")],
                trailing: matchSummary
            )
        }
        .frame(width: 720, height: 540)
        .paletteSurface()
        .onDisappear { model.cancel() }
        // Keep results live if the vault changes while the palette is open — the
        // revision counter bumps on every refresh (rename, external edit, create,
        // delete), and mtime keying re-reads only what actually changed.
        .onChange(of: vault.revision) { runSearch() }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return, phases: .down) { handleReturn($0.modifiers) }
        .onExitCommand { ui.showSearch = false }
    }

    @ViewBuilder
    private func elementView(_ element: Element) -> some View {
        switch element {
        case .header(let fr):
            HStack(spacing: 6) {
                Image(systemName: "doc.text").font(.caption).foregroundStyle(.secondary)
                Text(fr.file.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("·").foregroundStyle(.tertiary)
                Text("\(fr.matchCount)").font(.caption).foregroundStyle(.secondary)
                if fr.file.relativePath != "\(fr.file.name).md" {
                    Text(fr.file.relativePath).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer()
            }
            .padding(.top, 8).padding(.bottom, 2).padding(.horizontal, 6)

        case let .snippet(file, snippet, flat):
            Text(snippetText(snippet))
                .font(.system(size: 12.5))
                .lineLimit(2)
                .padding(.vertical, 5).padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(flat == selected ? settings.selectionFill : .clear))
                .contentShape(Rectangle())
                .id(flat)
                .onTapGesture { open(file, snippet, newTab: false) }
        }
    }

    /// Render the snippet line with every term hit emphasized.
    private func snippetText(_ s: ContentSearchModel.Snippet) -> AttributedString {
        var attr = AttributedString(s.line)
        for range in s.ranges {
            if let lo = AttributedString.Index(range.lowerBound, within: attr),
               let hi = AttributedString.Index(range.upperBound, within: attr) {
                attr[lo..<hi].inlinePresentationIntent = .stronglyEmphasized
                attr[lo..<hi].foregroundColor = settings.selectionTint
            }
        }
        return attr
    }

    @ViewBuilder private var emptyState: some View {
        if !query.isEmpty, model.results.isEmpty, !model.isSearching {
            Text("No matches").foregroundStyle(.secondary)
        } else if query.isEmpty {
            Text("Type to search across every document").foregroundStyle(.secondary)
        }
    }

    private var matchSummary: String? {
        guard !query.isEmpty, !model.results.isEmpty else { return nil }
        let base = "\(model.totalMatches) \(model.totalMatches == 1 ? "match" : "matches") in \(model.totalFiles) \(model.totalFiles == 1 ? "file" : "files")"
        return model.capped ? "\(base) · top \(ContentSearchModel.fileCap)" : base
    }

    // MARK: Actions

    private func runSearch() {
        selected = 0
        model.search(query, files: scopedFiles)
    }

    private func move(_ delta: Int) {
        guard hitCount > 0 else { return }
        selected = min(max(selected + delta, 0), hitCount - 1)
    }

    private func handleSubmit(_ flags: NSEvent.ModifierFlags) {
        var mods: EventModifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        _ = handleReturn(mods)
    }

    private func handleReturn(_ modifiers: EventModifiers) -> KeyPress.Result {
        guard let (file, snippet) = hit(at: selected) else { return .handled }
        open(file, snippet, newTab: modifiers.contains(.command))
        return .handled
    }

    private func hit(at flat: Int) -> (MarkdownFile, ContentSearchModel.Snippet)? {
        var i = flat
        for fr in model.results {
            if i < fr.snippets.count { return (fr.file, fr.snippets[i]) }
            i -= fr.snippets.count
        }
        return nil
    }

    private func open(_ file: MarkdownFile, _ snippet: ContentSearchModel.Snippet, newTab: Bool) {
        // Set the jump before selecting so EditorPane observes it in the same update
        // and lands the find bar on this occurrence. Multi-term queries jump via
        // the snippet's own term — the find bar is a literal finder.
        ui.pendingFind = PendingFind(query: snippet.jumpTerm, occurrence: snippet.jumpOccurrence)
        vault.select(file.id, inNewTab: newTab)
        ui.showSearch = false
    }
}
