import SwiftUI
import AppKit

/// Hosts the active document: read-only `WKWebView` reader (Markdown or HTML),
/// optional inline rendered diff bar (`⌘D`), docked find bar (`⌘F`), hover-reveal
/// outline, inline backlinks bar, code-reference quick preview overlay, and
/// transient copy-reference toast.
struct DocumentPane: View {
    @EnvironmentObject private var vault: VaultStore
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var find = FindModel()

    @State private var computedDiff: DocumentDiff.Computed?
    @State private var diffUnavailableReason: String?
    @State private var diffCommitLabel: String?
    @State private var codePreview: CodePreviewTarget?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    private struct CodePreviewTarget: Equatable {
        let url: URL
        let line: Int?
    }

    private var diffTaskKey: String {
        guard ui.showDiff, let sel = vault.selection, !VaultStore.isHTML(sel) else { return "off" }
        return "\(sel.path)|\(ui.diffBaseline.rawValue)|\(vault.content.count)|\(vault.content.hashValue)|\(vault.revision)"
    }

    var body: some View {
        if let selection = vault.selection {
            let isHTML = VaultStore.isHTML(selection)
            if !isHTML, let issue = vault.noteReadIssue, vault.content.isEmpty {
                ContentUnavailableView("File unreadable", systemImage: "doc.questionmark",
                                       description: Text(issue.message))
                    .background(settings.paneBackground ?? Color(nsColor: .textBackgroundColor))
            } else if vault.isMissing(selection) && !isHTML && vault.content.isEmpty {
                missingPane(selection)
            } else {
                noteBody(selection, isHTML: isHTML)
                    .overlay(alignment: .bottom) {
                        if let toastMessage {
                            Text(toastMessage)
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(settings.surfaceStyle, in: Capsule())
                                .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                                .padding(.bottom, 16)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .overlay {
                        if let preview = codePreview {
                            codePreviewOverlay(preview)
                        }
                    }
                    .background(settings.paneBackground ?? Color(nsColor: .textBackgroundColor))
                    .background { findShortcuts }
                    .onChange(of: ui.pendingFind) { consumePendingFind() }
                    .onReceive(NotificationCenter.default.publisher(for: .folioFindInPage, object: ui)) { _ in
                        if !isHTML { find.open() }
                    }
                    .onAppear { consumePendingFind() }
                    .onChange(of: ui.escapePulse) {
                        if ui.showImageLightbox {
                            ui.showImageLightbox = false
                            ui.closeLightboxPulse &+= 1
                        }
                        else if codePreview != nil { codePreview = nil }
                        else if find.active { find.close() }
                        else if ui.showDiff { ui.showDiff = false }
                    }
                    .onChange(of: ui.showDiff) {
                        if ui.showDiff { selectBestDiffBaseline() }
                    }
                    .task(id: diffTaskKey) { recomputeDiff() }
            }
        } else {
            emptyPane
        }
    }

    /// When opening Diff, jump straight to the first baseline that actually has changes
    /// (Uncommitted → Previous Commit → Since Opened) so clicking Diff immediately shows
    /// something useful instead of landing on an empty "No changes" bar.
    private func selectBestDiffBaseline() {
        guard let sel = vault.selection, !VaultStore.isHTML(sel) else { return }
        for mode in [DiffBaseline.head, .lastCommit, .lastViewed] {
            if let base = vault.baselineContent(for: sel, mode: mode), base != vault.content {
                ui.diffBaseline = mode
                return
            }
        }
    }

    private func recomputeDiff() {
        guard ui.showDiff, let sel = vault.selection, !VaultStore.isHTML(sel) else {
            computedDiff = nil
            diffUnavailableReason = nil
            diffCommitLabel = nil
            return
        }
        diffCommitLabel = ui.diffBaseline == .lastCommit ? vault.previousCommitLabel(for: sel) : nil
        guard let baseline = vault.baselineContent(for: sel, mode: ui.diffBaseline) else {
            computedDiff = nil
            switch ui.diffBaseline {
            case .head:       diffUnavailableReason = "Untracked file (not in HEAD)"
            case .lastCommit: diffUnavailableReason = "Only one commit touches this file"
            case .lastViewed: diffUnavailableReason = "No snapshot yet"
            }
            return
        }
        diffUnavailableReason = nil
        computedDiff = DocumentDiff.compute(baseline: baseline, current: vault.content)
    }

    private func missingPane(_ url: URL) -> some View {
        ContentUnavailableView {
            Label("File not found", systemImage: "doc.questionmark")
        } description: {
            Text("\(vault.relativePath(for: url)) is no longer on disk.")
        }
        .background(settings.paneBackground ?? Color(nsColor: .textBackgroundColor))
    }

    private func statusRibbon(_ message: String, icon: String = "exclamationmark.triangle.fill") -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(message)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityAddTraits(.isStaticText)
    }

    private func diffBar(for selection: URL) -> some View {
        HStack(spacing: 10) {
            Text("Compare")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 2) {
                ForEach(DiffBaseline.allCases) { mode in
                    let active = ui.diffBaseline == mode
                    Button {
                        ui.diffBaseline = mode
                    } label: {
                        Text(mode.label)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(active ? settings.selectionFill : .clear,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .foregroundStyle(active ? settings.selectionTint : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            if let reason = diffUnavailableReason {
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let diff = computedDiff {
                if diff.isEmpty {
                    let emptyLabel: String = switch ui.diffBaseline {
                    case .head:       "Clean (matches HEAD)"
                    case .lastCommit: "Identical to previous commit"
                    case .lastViewed: "Unchanged since opened"
                    }
                    Text(emptyLabel)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 6) {
                        if diff.addedLines > 0 {
                            Text("+\(diff.addedLines)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.green)
                        }
                        if diff.removedLines > 0 {
                            Text("−\(diff.removedLines)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.red)
                        }
                        if let label = diffCommitLabel {
                            Text("vs \(label)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            if ui.diffBaseline == .lastViewed, let diff = computedDiff, !diff.isEmpty {
                Button("Mark Seen") {
                    vault.markViewedSnapshot(for: selection)
                    recomputeDiff()
                }
                .font(.system(size: 11.5, weight: .medium))
                .buttonStyle(.borderless)
                .foregroundStyle(settings.selectionTint)
            }

            Button { ui.showDiff = false } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close Diff (⌘D)")
            .accessibilityLabel("Close diff")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.035))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var emptyPane: some View {
        Grid(alignment: .center, horizontalSpacing: 16, verticalSpacing: 13) {
            emptyAction("Search files", keys: "⌘K") { ui.showQuickSwitcher = true }
            emptyAction("Search in repository", keys: "⇧⌘F") { ui.showSearch = true }
            emptyAction("Command palette", keys: "⌘P") { ui.showCommandPalette = true }
            emptyAction("Switch repository", keys: "⇧⌘O") { ui.showVaultSwitcher = true }
            emptyAction("All shortcuts", keys: "⌘/") { ui.showShortcuts = true }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyAction(_ label: String, keys: String, action: @escaping () -> Void) -> some View {
        GridRow {
            Button(action: action) {
                Text(label).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .gridColumnAlignment(.trailing)
            Text(keys)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .gridColumnAlignment(.leading)
        }
    }

    private func noteBody(_ selection: URL, isHTML: Bool) -> some View {
        VStack(spacing: 0) {
            if let issue = vault.noteReadIssue {
                statusRibbon("\(issue.message) Showing the last version read.")
            } else if vault.isSelectionMissing {
                statusRibbon("No longer on disk. Showing the last version read.")
            } else if vault.isAdHocFile(selection) {
                statusRibbon("Opened outside indexed tree (gitignored or hidden): \(vault.relativePath(for: selection))",
                             icon: "eye.slash")
            }
            if ui.showDiff && !isHTML {
                diffBar(for: selection)
            }
            if find.active && !isHTML {
                FindBar(find: find)
                    .frame(maxWidth: max(settings.readableWidth, 640))
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(1)
            }
            NoteReader(
                find: find,
                diffOverlay: ui.showDiff ? computedDiff?.overlay : nil,
                onOpenCodeRef: { url, line in
                    let cmdHeld = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
                    if cmdHeld {
                        settings.externalEditor.open(url, line: line)
                    } else {
                        codePreview = CodePreviewTarget(url: url, line: line)
                    }
                },
                onCopyQuoteRef: { ref in
                    let formatted = ref.formatted(relativePath: vault.relativePath(for: selection))
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formatted, forType: .string)
                    showToast(ref.text.isEmpty ? "Copied file reference" : "Copied quote with reference")
                }
            )
            .overlay(alignment: .trailing) {
                if !isHTML {
                    OutlineFloater().padding(.trailing, 10)
                }
            }
        }
        .animation(.smooth(duration: 0.18), value: find.active)
    }

    // MARK: - Code Reference Quick Preview Overlay

    private func codePreviewOverlay(_ target: CodePreviewTarget) -> some View {
        let rel = vault.relativePath(for: target.url)
        let lines = Self.loadCodeSnippet(url: target.url, around: target.line)
        return ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture { codePreview = nil }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.plaintext").foregroundStyle(.secondary)
                    Text(target.line.map { "\(rel):\($0)" } ?? rel)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Copy Ref") {
                        let ref = target.line.map { "`\(rel):\($0)`" } ?? "`\(rel)`"
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ref, forType: .string)
                        showToast("Copied \(ref)")
                    }
                    .font(.system(size: 11.5)).buttonStyle(.borderless)
                    Button("Open in \(settings.externalEditor.label)") {
                        settings.externalEditor.open(target.url, line: target.line)
                        codePreview = nil
                    }
                    .font(.system(size: 11.5, weight: .medium)).buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button { codePreview = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(lines, id: \.number) { entry in
                            let isTarget = entry.number == target.line
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(entry.number)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(isTarget ? settings.selectionTint : .secondary)
                                    .frame(width: 42, alignment: .trailing)
                                Text(entry.text)
                                    .font(.system(size: 12, design: .monospaced))
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 1.5)
                            .background(isTarget ? settings.selectionFill : .clear)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            .frame(width: 680, height: 420)
            .paletteSurface()
        }
        .transition(.opacity)
    }

    private struct SnippetLine {
        let number: Int
        let text: String
    }

    private static func loadCodeSnippet(url: URL, around targetLine: Int?) -> [SnippetLine] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return [SnippetLine(number: 1, text: "(Unable to read file as UTF-8)")]
        }
        let all = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard !all.isEmpty else { return [] }
        let center = max(1, min(targetLine ?? 1, all.count))
        let start = targetLine == nil ? 1 : max(1, center - 15)
        let end = targetLine == nil ? min(all.count, 80) : min(all.count, center + 35)
        return (start...end).map { SnippetLine(number: $0, text: all[$0 - 1]) }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { toastMessage = message }
        toastTask = Task {
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
        }
    }

    private func consumePendingFind() {
        guard let pending = ui.pendingFind else { return }
        ui.pendingFind = nil
        find.query = pending.query
        find.active = true
        find.current = pending.occurrence
        find.focusRequest &+= 1
    }

    private var findShortcuts: some View {
        ZStack {
            Button("") { find.open() }.keyboardShortcut("f", modifiers: .command)
            Button("") { find.next() }.keyboardShortcut("g", modifiers: .command)
            Button("") { find.prev() }.keyboardShortcut("g", modifiers: [.command, .shift])
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}
