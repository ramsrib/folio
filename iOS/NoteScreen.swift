import SwiftUI

/// A single note: reading mode (shared ReadingView) with a toggle to a light
/// Markdown editor. Edits write back through VaultStore's debounced save.
struct NoteScreen: View {
    let file: MarkdownFile
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var find = FindModel()
    @FocusState private var findFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if ui.mode == .edit, !vault.isSelectionMissing {
                MarkdownEditScreen()
            } else {
                if find.active { findBar }
                ReadingView(find: find)
            }
        }
        .background(settings.paneBackground ?? Color(.systemBackground))
        .navigationTitle(vault.selection.map { $0.deletingPathExtension().lastPathComponent } ?? file.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if ui.mode == .read {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Find in Page", systemImage: "magnifyingglass") { find.open() }
                        .keyboardShortcut("f")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        ui.mode = ui.mode == .edit ? .read : .edit
                    }
                } label: {
                    Image(systemName: ui.mode == .edit ? "book" : "pencil.line")
                }
                .accessibilityLabel(ui.mode == .edit ? "Reading mode" : "Edit")
                // A note whose file is gone from disk is read-only: the store
                // holds no write target for it, so an editor here would take
                // edits that could never be saved.
                .disabled(vault.isSelectionMissing)
            }
        }
        .onAppear { vault.select(file.id); ui.mode = .read }
        .onChange(of: ui.mode) { if ui.mode == .edit { find.close() } }
        .onChange(of: find.focusRequest) { findFocused = true }
        .onDisappear { vault.flushSave() }
        // The file can go while the screen is up (deleted on the Mac and synced,
        // or from the Files app); leave the editor the moment it does.
        .onChange(of: vault.isSelectionMissing) {
            if vault.isSelectionMissing { ui.mode = .read }
        }
    }

    private var findBar: some View {
        HStack {
            TextField("Find in Page", text: $find.query)
                .focused($findFocused)
                .submitLabel(.search)
                .onSubmit { find.next() }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !find.query.isEmpty {
                Text(find.total == 0 ? "0 matches" : "\(find.current + 1) of \(find.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button("Previous Match", systemImage: "chevron.up") { find.prev() }
                .disabled(find.total == 0)
            Button("Next Match", systemImage: "chevron.down") { find.next() }
                .disabled(find.total == 0)
            Button("Close Find", systemImage: "xmark") { find.close() }
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

}

/// Plain Markdown editor; saves back via VaultStore (debounced) on each change.
private struct MarkdownEditScreen: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        TextEditor(text: $vault.content)
            .font(.system(size: settings.bodyFontSize, design: settings.readingFont.design))
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .background(settings.paneBackground ?? Color(.systemBackground))
            .padding(.horizontal, 12)
            .onChange(of: vault.content) { vault.contentEdited() }
            .autocorrectionDisabled(false)
    }
}
