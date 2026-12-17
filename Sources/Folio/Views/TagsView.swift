import SwiftUI

/// Browse all tags (inline `#tags` + frontmatter `tags:`); pick one to see its
/// notes. Styled to match the Quick Switcher / Command Palette.
struct TagsView: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @State private var query = ""
    @State private var selected = 0
    @State private var selectedTag: String?

    private var tags: [(tag: String, count: Int)] {
        let q = query.lowercased()
        return vault.allTags.filter { q.isEmpty || $0.tag.lowercased().contains(q) }
    }
    private var notes: [MarkdownFile] {
        guard let t = selectedTag else { return [] }
        let q = query.lowercased()
        return vault.notes(forTag: t).filter { q.isEmpty || $0.name.lowercased().contains(q) }
    }
    private var rowCount: Int { selectedTag == nil ? tags.count : notes.count }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if selectedTag == nil {
                            tagRows
                        } else if notes.isEmpty {
                            ContentUnavailableView("No documents", systemImage: "doc.text")
                                .frame(maxWidth: .infinity, minHeight: 320)
                        } else {
                            noteRows
                        }
                    }
                    .padding(8)
                    // Distinct identity per mode so the lazy stack rebuilds rows on
                    // drill-in instead of reusing tag rows (both use .id(idx)).
                    .id(selectedTag ?? "__tags__")
                }
                .background(ThinScrollers())
                .animation(.easeOut(duration: 0.12), value: selected)
                .onChange(of: selected) {
                    if selectedTag == nil, tags.indices.contains(selected) {
                        proxy.scrollTo(tags[selected].tag, anchor: .center)
                    } else if selectedTag != nil, notes.indices.contains(selected) {
                        proxy.scrollTo(notes[selected].id, anchor: .center)
                    }
                }
            }
            Divider().opacity(0.6)
            PaletteFooter(hints: [
                ("↩", selectedTag == nil ? "view documents" : "open"),
                ("esc", selectedTag == nil ? "close" : "back"),
            ])
        }
        .frame(width: 620, height: 460)
        .paletteSurface()
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { activate(); return .handled }
        .onExitCommand { back() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if selectedTag != nil {
                Button { back() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Back to tags")
            }
            Image(systemName: selectedTag == nil ? "number" : "tag")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            PaletteTextField(text: $query,
                             placeholder: selectedTag == nil ? "Filter tags…" : "Filter #\(selectedTag!)…",
                             onSubmit: { _ in activate() },
                             onMoveUp: { move(-1) }, onMoveDown: { move(1) })
                .frame(height: 22)
                .onChange(of: query) { selected = 0 }
        }
        .padding(16)
    }

    private var tagRows: some View {
        ForEach(Array(tags.enumerated()), id: \.element.tag) { idx, item in
            HStack {
                Text("#\(item.tag)")
                Spacer()
                Text("\(item.count)").font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(rowBackground(idx))
            .onTapGesture { selected = idx; activate() }
        }
    }

    private var noteRows: some View {
        ForEach(Array(notes.enumerated()), id: \.element.id) { idx, file in
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(file.name).lineLimit(1)
                Spacer()
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(rowBackground(idx))
            .onTapGesture { selected = idx; activate() }
        }
    }

    private func rowBackground(_ idx: Int) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(idx == selected ? settings.selectionFill : .clear)
    }

    private func move(_ delta: Int) {
        guard rowCount > 0 else { return }
        selected = min(max(selected + delta, 0), rowCount - 1)
    }

    private func activate() {
        if selectedTag == nil {
            guard tags.indices.contains(selected) else { return }
            selectedTag = tags[selected].tag
            query = ""; selected = 0
        } else {
            guard notes.indices.contains(selected) else { return }
            vault.select(notes[selected].id)
            ui.showTags = false
        }
    }

    private func back() {
        if selectedTag != nil { selectedTag = nil; query = ""; selected = 0 }
        else { ui.showTags = false }
    }
}
