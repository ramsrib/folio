import SwiftUI

/// ⌘, — Settings overlay styled in Folio's own split-pane chrome: sidebar-tinted
/// left navigation rail + flat, hairline-divided controls on the right. Every
/// change applies live; Esc or clicking outside dismisses.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case appearance, general
        var id: String { rawValue }
        var label: String {
            switch self {
            case .appearance: return "Appearance"
            case .general:    return "General"
            }
        }
        var icon: String {
            switch self {
            case .appearance: return "paintpalette"
            case .general:    return "slider.horizontal.3"
            }
        }
    }

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var ui: UIState
    @Environment(\.colorScheme) private var colorScheme
    @State private var pane: Pane
    @State private var closeHovered = false

    init(initialPane: Pane = .appearance) {
        _pane = State(initialValue: initialPane)
    }

    private var railBackground: Color {
        if let sidebar = settings.sidebarBackground { return sidebar }
        return Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.035)
    }

    var body: some View {
        HStack(spacing: 0) {
            navRail
            Divider().opacity(0.6)
            detailPane
        }
        .frame(width: 700, height: 520)
        .paletteSurface()
        .onExitCommand { ui.showSettings = false }
    }

    // MARK: - Left Rail (mirrors Folio's sidebar)

    private var navRail: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 18)
                .padding(.bottom, 10)

            ForEach(Pane.allCases) { item in
                let active = pane == item
                Button {
                    withAnimation(.easeOut(duration: 0.12)) { pane = item }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.icon)
                            .font(.system(size: 13, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? settings.selectionTint : .secondary)
                            .frame(width: 18)
                        Text(item.label)
                            .font(.system(size: 13.5, weight: active ? .medium : .regular))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(active ? settings.selectionFill : .clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(width: 176)
        .frame(maxHeight: .infinity)
        .background(railBackground)
    }

    // MARK: - Right Detail Pane

    private var detailPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text(pane.label)
                    .font(.system(size: 16.5, weight: .semibold))
                Spacer()
                Button { ui.showSettings = false } label: {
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
            .padding(.horizontal, 26)
            .padding(.vertical, 15)

            Divider().opacity(0.55)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch pane {
                    case .appearance: appearanceRows
                    case .general:    generalRows
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 10)
            }
            .background(ThinScrollers())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Appearance Pane

    private var appearanceRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Theme swatches
            VStack(alignment: .leading, spacing: 11) {
                Text("Theme")
                    .font(.system(size: 13.5, weight: .medium))
                HStack(spacing: 10) {
                    ForEach(AppTheme.allCases) { theme in
                        ThemeSwatch(
                            theme: theme,
                            selected: settings.theme == theme,
                            tint: settings.selectionTint
                        ) {
                            withAnimation(.easeOut(duration: 0.14)) { settings.theme = theme }
                        }
                    }
                }
            }
            .padding(.vertical, 16)

            rowDivider

            // Font
            settingRow(title: "Reading font") {
                FolioSegmented(
                    options: ReadingFont.allCases,
                    selection: $settings.readingFont,
                    tint: settings.selectionTint,
                    selectionFill: settings.selectionFill
                ) { font in
                    Text(font == .mono ? "Mono" : font.label)
                        .font(.system(size: 12.5, weight: settings.readingFont == font ? .semibold : .regular, design: font.design))
                }
                .frame(width: 248)
            }

            rowDivider

            // Text size
            settingRow(title: "Text size") {
                HStack(spacing: 10) {
                    if Int(settings.bodyFontSize) != 17 {
                        Button("Reset") { settings.resetTextSize() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(settings.selectionTint)
                    }
                    FolioSlider(value: $settings.bodyFontSize, range: 13...24, step: 1, tint: settings.selectionTint)
                    Text("\(Int(settings.bodyFontSize)) pt")
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                .frame(width: 248)
            }

            rowDivider

            // Line width
            settingRow(title: "Line width") {
                HStack(spacing: 10) {
                    FolioSlider(value: $settings.readableWidth, range: 560...980, step: 20, tint: settings.selectionTint)
                        .opacity(settings.fullWidth ? 0.32 : 1)
                        .allowsHitTesting(!settings.fullWidth)
                    Text(settings.fullWidth ? "Full" : "\(Int(settings.readableWidth)) px")
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                .frame(width: 248)
            }

            rowDivider

            // Full width
            settingRow(title: "Full width", caption: "Fill the pane instead of a centered column.") {
                FolioSwitch(isOn: $settings.fullWidth, tint: settings.selectionTint)
            }
        }
    }

    // MARK: - General Pane

    private var lineBreakCaption: String {
        switch settings.lineBreaks {
        case .auto:     return "Reflow wrapped paragraphs; keep intentional breaks."
        case .preserve: return "Keep every single newline as a line break."
        case .reflow:   return "Join lines into paragraphs (CommonMark)."
        }
    }

    private var generalRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Line breaks
            settingRow(title: "Line breaks", caption: lineBreakCaption) {
                FolioSegmented(
                    options: LineBreakMode.allCases,
                    selection: $settings.lineBreaks,
                    tint: settings.selectionTint,
                    selectionFill: settings.selectionFill
                ) { mode in
                    Text(mode.label)
                        .font(.system(size: 12.5, weight: settings.lineBreaks == mode ? .semibold : .regular))
                }
                .frame(width: 248)
            }

            rowDivider

            // Show inline title
            settingRow(title: "Show inline title", caption: "Show filename heading above document body.") {
                FolioSwitch(isOn: $settings.showInlineTitle, tint: settings.selectionTint)
            }

            rowDivider

            // Load remote images
            settingRow(title: "Load remote images", caption: "Fetches https:// images from external hosts.") {
                FolioSwitch(isOn: $settings.loadRemoteImages, tint: settings.selectionTint)
            }

            rowDivider

            // Font smoothing
            settingRow(title: "Font smoothing", caption: "Applies on relaunch.") {
                FolioSegmented(
                    options: FontSmoothing.allCases,
                    selection: $settings.fontSmoothing,
                    tint: settings.selectionTint,
                    selectionFill: settings.selectionFill
                ) { mode in
                    Text(mode == .system ? "Crisp" : mode.label)
                        .font(.system(size: 12.5, weight: settings.fontSmoothing == mode ? .semibold : .regular))
                }
                .frame(width: 248)
            }

            rowDivider

            // External editor
            settingRow(title: "External editor", caption: "For ⌘E and clicked file:line links.") {
                FolioSegmented(
                    options: ExternalEditor.allCases,
                    selection: $settings.externalEditor,
                    tint: settings.selectionTint,
                    selectionFill: settings.selectionFill
                ) { editor in
                    let short: String = switch editor {
                    case .system: "Default"
                    case .cursor: "Cursor"
                    case .vscode: "VS Code"
                    case .zed:    "Zed"
                    }
                    Text(short)
                        .font(.system(size: 12, weight: settings.externalEditor == editor ? .semibold : .regular))
                }
                .frame(width: 248)
            }

            rowDivider

            // Gitignored files
            settingRow(title: "Include .gitignore’d files", caption: "Show ignored files in sidebar and search.") {
                FolioSwitch(isOn: $settings.includeIgnoredFiles, tint: settings.selectionTint)
            }
        }
    }

    // MARK: - Shared Row Helpers

    private var rowDivider: some View {
        Divider().opacity(0.42)
    }

    private func settingRow<Control: View>(
        title: String,
        caption: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                if let caption {
                    Text(caption)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .padding(.vertical, 14)
    }
}

// MARK: - Quiet Native-Style Controls

private struct ThemeSwatch: View {
    let theme: AppTheme
    let selected: Bool
    let tint: Color
    let action: () -> Void
    @State private var hovered = false

    private var name: String {
        switch theme {
        case .system:  return "System"
        case .light:   return "Light"
        case .dark:    return "Dark"
        case .paper:   return "Paper"
        case .frosted: return "Frosted"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                thumbnail
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                selected ? tint : Color.primary.opacity(hovered ? 0.24 : 0.12),
                                lineWidth: selected ? 2 : 0.75
                            )
                    )
                Text(name)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private var thumbnail: some View {
        switch theme {
        case .system:
            GeometryReader { geo in
                let half = geo.size.width / 2
                HStack(spacing: 0) {
                    miniPage(sidebar: Color(red: 0.94, green: 0.94, blue: 0.95),
                             page: .white, ink: Color(white: 0.2), accent: .blue, sidebarW: 11)
                        .frame(width: half)
                    miniPage(sidebar: Color(white: 0.14),
                             page: Color(white: 0.10), ink: Color(white: 0.85), accent: .blue, sidebarW: 11)
                        .frame(width: half)
                }
            }
        case .light:
            miniPage(sidebar: Color(red: 0.95, green: 0.95, blue: 0.96),
                     page: .white, ink: Color(white: 0.2), accent: .blue)
        case .dark:
            miniPage(sidebar: Color(white: 0.15),
                     page: Color(white: 0.10), ink: Color(white: 0.86), accent: Color(red: 0.42, green: 0.65, blue: 0.98))
        case .paper:
            miniPage(sidebar: Color(red: 245/255, green: 237/255, blue: 214/255),
                     page: Color(red: 250/255, green: 245/255, blue: 230/255),
                     ink: Color(red: 58/255, green: 45/255, blue: 26/255),
                     accent: Color(red: 140/255, green: 102/255, blue: 51/255))
        case .frosted:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.78, green: 0.84, blue: 0.92), Color(red: 0.88, green: 0.84, blue: 0.90)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                miniPage(sidebar: .white.opacity(0.45), page: .white.opacity(0.84),
                         ink: Color(white: 0.2), accent: Color(red: 0.25, green: 0.48, blue: 0.88))
            }
        }
    }

    private func miniPage(sidebar: Color, page: Color, ink: Color, accent: Color, sidebarW: CGFloat = 19) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.75)).frame(width: max(5, sidebarW - 9), height: 2)
                RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.25)).frame(width: max(5, sidebarW - 10), height: 1.5)
                RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.20)).frame(width: max(6, sidebarW - 8), height: 1.5)
                Spacer(minLength: 0)
            }
            .padding(.top, 8).padding(.horizontal, sidebarW < 14 ? 2.5 : 4)
            .frame(width: sidebarW)
            .frame(maxHeight: .infinity, alignment: .leading)
            .background(sidebar)

            Rectangle().fill(ink.opacity(0.08)).frame(width: 0.5)

            VStack(alignment: .leading, spacing: 3.5) {
                RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.75)).frame(width: 22, height: 3)
                RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.28)).frame(maxWidth: .infinity).frame(height: 1.5)
                RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.22)).frame(width: 26, height: 1.5)
                Spacer(minLength: 0)
            }
            .padding(.top, 8).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(page)
        }
    }
}

private struct FolioSegmented<Option: Identifiable & Hashable, Label: View>: View {
    let options: [Option]
    @Binding var selection: Option
    let tint: Color
    let selectionFill: Color
    @ViewBuilder let label: (Option) -> Label

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = selection == option
                Button {
                    withAnimation(.easeOut(duration: 0.12)) { selection = option }
                } label: {
                    label(option)
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(active ? selectionFill.opacity(0.95) : .clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
    }
}

private struct FolioSwitch: View {
    @Binding var isOn: Bool
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? tint : Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.19))
                    .overlay(
                        Capsule()
                            .strokeBorder(isOn ? .clear : Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.14),
                                          lineWidth: 0.5)
                    )
                    .frame(width: 36, height: 20)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.22), radius: 1.4, y: 0.5)
                    .frame(width: 16, height: 16)
                    .padding(2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

private struct FolioSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let span = max(range.upperBound - range.lowerBound, 0.001)
            let ratio = min(max((value - range.lowerBound) / span, 0), 1)
            let thumbX = ratio * (width - 15)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.20 : 0.16))
                    .frame(height: 4)
                Capsule()
                    .fill(tint)
                    .frame(width: max(4, thumbX + 7.5), height: 4)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(tint.opacity(0.55), lineWidth: 1))
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: 15, height: 15)
                    .offset(x: thumbX)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let clamped = min(max(drag.location.x - 7.5, 0), width - 15)
                        let pct = clamped / max(width - 15, 1)
                        let raw = range.lowerBound + pct * span
                        let snapped = (raw / step).rounded() * step
                        value = min(max(snapped, range.lowerBound), range.upperBound)
                    }
            )
        }
        .frame(height: 20)
    }
}
