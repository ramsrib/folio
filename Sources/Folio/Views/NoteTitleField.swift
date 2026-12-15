import SwiftUI

/// Notion-style large page title at the top of a note. In Writing mode it's an
/// editable field — editing it renames the file (and updates links across the
/// vault) on commit. In Reading mode it's plain, non-focusable text, so clicking
/// it never steals keyboard focus from the page.
struct NoteTitleField: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @State private var title = ""
    @FocusState private var focused: Bool

    private var titleSize: CGFloat { Typography.headingSize(1, body: settings.bodyFontSize) }
    private var titleFont: Font { .system(size: titleSize, weight: .bold, design: settings.readingFont.design) }

    var body: some View {
        Group {
            if ui.mode == .read {
                Text(title.isEmpty ? "Untitled" : title)
                    .font(titleFont)
                    .tracking(Typography.tracking(forSize: titleSize))
                    .foregroundStyle(title.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Untitled", text: $title)
                    .textFieldStyle(.plain)
                    .font(titleFont)
                    .tracking(Typography.tracking(forSize: titleSize))
                    .focused($focused)
                    .onSubmit(commit)
                    // NSTextField edits through the window's shared field editor,
                    // so its caret is unreachable from here; `.tint` is the hook
                    // SwiftUI gives for it.
                    .tint(settings.selectionTint)
            }
        }
        .onChange(of: vault.selection) { load() }
        .onAppear(perform: load)
    }

    private func load() {
        title = vault.selection.map { ($0.lastPathComponent as NSString).deletingPathExtension } ?? ""
    }

    private func commit() {
        guard let sel = vault.selection else { return }
        let current = (sel.lastPathComponent as NSString).deletingPathExtension
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != current { vault.rename(sel, to: trimmed) }
        else { load() }
    }
}


/// The title and the text container share the column's inset and content width.
struct NoteTitleColumn: Layout {
    let width: CGFloat
    private let linePadding: CGFloat = 5   // NSTextContainer's line-fragment padding

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let title = subviews.first else { return .zero }
        let available = proposal.width ?? title.sizeThatFits(.unspecified).width + 64
        let metrics = Typography.columnMetrics(in: available, preferred: width)
        let size = title.sizeThatFits(ProposedViewSize(width: metrics.width - 2 * linePadding, height: nil))
        return CGSize(width: available, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let metrics = Typography.columnMetrics(in: bounds.width, preferred: width)
        subviews.first?.place(at: CGPoint(x: bounds.minX + metrics.inset + linePadding, y: bounds.minY),
                              anchor: .topLeading,
                              proposal: ProposedViewSize(width: metrics.width - 2 * linePadding, height: bounds.height))
    }
}
