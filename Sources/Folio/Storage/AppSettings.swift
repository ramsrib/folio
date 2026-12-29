import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark, paper, frosted
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system:  return "System"
        case .light:   return "Light"
        case .dark:    return "Dark"
        case .paper:   return "Paper (warm)"
        case .frosted: return "Frosted (glass)"
        }
    }
}

enum ReadingFont: String, CaseIterable, Identifiable {
    case system, serif, mono
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System"
        case .serif:  return "Serif"
        case .mono:   return "Monospace"
        }
    }
    var design: Font.Design {
        switch self {
        case .system: return .default
        case .serif:  return .serif
        case .mono:   return .monospaced
        }
    }
}

enum FontSmoothing: String, CaseIterable, Identifiable {
    case system, smooth, smoother
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system:   return "Crisp (system)"
        case .smooth:   return "Smooth"
        case .smoother: return "Smoother"
        }
    }
    /// Core Text's stem-darkening level (`AppleFontSmoothing`): nil = leave the
    /// system default; 2/3 = medium/strong darkening — the fuller, softer look
    /// browsers (and so Obsidian/Notion) apply to text by default.
    var appleFontSmoothing: Int? {
        switch self {
        case .system: return nil
        case .smooth: return 2
        case .smoother: return 3
        }
    }
}

/// How a single newline inside a paragraph is treated.
enum LineBreakMode: String, CaseIterable, Identifiable {
    /// Decide per paragraph. Text wrapped at a column reflows; deliberate short
    /// breaks are kept. Right far more often than either fixed choice, because
    /// this is a property of the document, not of the reader.
    case auto
    /// Obsidian's behavior: every newline is a line break.
    case preserve
    /// CommonMark/GitHub: lines join with a space.
    case reflow

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto:     return "Auto"
        case .preserve: return "Preserve"
        case .reflow:   return "Reflow"
        }
    }
    var help: String {
        switch self {
        case .auto:     return "Reflow hard-wrapped paragraphs, keep deliberate breaks"
        case .preserve: return "Every line break is a line break (Obsidian)"
        case .reflow:   return "Lines join into a paragraph (CommonMark)"
        }
    }
}

/// A highlight is a wash plus, optionally, the ink to draw text on it. A
/// marker-pen highlight is opaque enough that it has to darken the text under it;
/// a soft tint leaves the text alone so a link stays a link.
struct Highlight {
    var background: PlatformColor
    var foreground: PlatformColor?
}

/// User-facing appearance settings, persisted to UserDefaults and applied live.
@MainActor
final class AppSettings: ObservableObject {
    @Published var theme: AppTheme { didSet { d.set(theme.rawValue, forKey: FolioDefaults.theme.key) } }
    @Published var readingFont: ReadingFont { didSet { d.set(readingFont.rawValue, forKey: FolioDefaults.readingFont.key) } }
    @Published var bodyFontSize: Double { didSet { d.set(bodyFontSize, forKey: FolioDefaults.bodyFontSize.key) } }
    @Published var readableWidth: Double { didSet { d.set(readableWidth, forKey: FolioDefaults.readableWidth.key) } }
    /// The big Notion-style page title at the top of a note. Off by default —
    /// the tab already names the note, so the heading mostly costs vertical
    /// space. It's the rename-in-place affordance too, though, so it stays a
    /// toggle (like Obsidian's "Show inline title") rather than going away.
    @Published var loadRemoteImages: Bool { didSet { d.set(loadRemoteImages, forKey: FolioDefaults.loadRemoteImages.key) } }
    @Published var showInlineTitle: Bool { didSet { d.set(showInlineTitle, forKey: FolioDefaults.showInlineTitle.key) } }
    @Published var lineBreaks: LineBreakMode { didSet { d.set(lineBreaks.rawValue, forKey: FolioDefaults.lineBreaks.key) } }
    @Published var externalEditor: ExternalEditor { didSet { d.set(externalEditor.rawValue, forKey: FolioDefaults.externalEditor.key) } }
    @Published var includeIgnoredFiles: Bool { didSet { d.set(includeIgnoredFiles, forKey: FolioDefaults.includeIgnoredFiles.key) } }
    /// Let the note fill the pane instead of sitting in a measured column. A wide
    /// window trades reading measure for less scrolling — worth having as a choice
    /// rather than a fixed answer.
    @Published var fullWidth: Bool { didSet { d.set(fullWidth, forKey: FolioDefaults.fullWidth.key) } }
    /// Per-document wide layout overrides (canonical file paths), just like
    /// Notion's per-page Full Width toggle, so data-heavy docs can open wide
    /// without widening prose notes.
    @Published var wideNotes: Set<String> {
        didSet { d.set(Array(wideNotes).sorted(), forKey: FolioDefaults.wideNotes.key) }
    }

    /// Width the note should occupy, or `.infinity` for full width — every
    /// consumer clamps this against its own bounds, so "unbounded" reads as "as
    /// wide as there is room for", and the infinity is also how the text views
    /// know to switch to the roomier full-width margin.
    var columnWidth: Double { fullWidth ? .infinity : readableWidth }

    func isWide(for note: URL?) -> Bool {
        if fullWidth { return true }
        guard let note else { return false }
        return wideNotes.contains(note.standardizedFileURL.path)
    }

    func columnWidth(for note: URL?) -> Double {
        isWide(for: note) ? .infinity : readableWidth
    }

    func toggleWide(for note: URL) {
        let key = note.standardizedFileURL.path
        if fullWidth {
            fullWidth = false
            wideNotes.remove(key)
        } else if wideNotes.contains(key) {
            wideNotes.remove(key)
        } else {
            wideNotes.insert(key)
        }
    }

    /// Core Text reads `AppleFontSmoothing` from the app's defaults domain at
    /// launch, so changes take effect on next launch (the settings row says so).
    @Published var fontSmoothing: FontSmoothing {
        didSet {
            d.set(fontSmoothing.rawValue, forKey: FolioDefaults.fontSmoothing.key)
            if let level = fontSmoothing.appleFontSmoothing {
                d.set(level, forKey: "AppleFontSmoothing")
            } else {
                d.removeObject(forKey: "AppleFontSmoothing")
            }
        }
    }

    private let d = UserDefaults.standard

    init() {
        FolioDefaults.migrate(in: d)
        theme = AppTheme(rawValue: d.string(forKey: FolioDefaults.theme.key) ?? "") ?? .system
        readingFont = ReadingFont(rawValue: d.string(forKey: FolioDefaults.readingFont.key) ?? "") ?? .system
        bodyFontSize = d.object(forKey: FolioDefaults.bodyFontSize.key) as? Double ?? 17
        // 740pt keeps one unified column across prose, tables, charts, and diagrams
        // without jarring width jumps, while staying comfortable for long-form reading.
        readableWidth = d.object(forKey: FolioDefaults.readableWidth.key) as? Double ?? 740
        loadRemoteImages = d.object(forKey: FolioDefaults.loadRemoteImages.key) as? Bool ?? true
        showInlineTitle = d.object(forKey: FolioDefaults.showInlineTitle.key) as? Bool ?? false
        // Migration from the old Bool, which defaulted to true. Only `false` is
        // evidence of an actual choice — `true` is indistinguishable from the
        // default, and the key gets written back as a side effect of merely
        // opening Settings, so treating it as intent would pin people to
        // .preserve and Auto would never run for anyone.
        if let mode = d.string(forKey: FolioDefaults.lineBreaks.key) {
            lineBreaks = LineBreakMode(rawValue: mode) ?? .auto
        } else if d.object(forKey: FolioDefaults.preserveLineBreaks.key) as? Bool == false {
            lineBreaks = .reflow
        } else {
            lineBreaks = .auto
        }
        fullWidth = d.object(forKey: FolioDefaults.fullWidth.key) as? Bool ?? false
        wideNotes = Set(d.stringArray(forKey: FolioDefaults.wideNotes.key) ?? [])
        fontSmoothing = FontSmoothing(rawValue: d.string(forKey: FolioDefaults.fontSmoothing.key) ?? "") ?? .system
        externalEditor = ExternalEditor(rawValue: d.string(forKey: FolioDefaults.externalEditor.key) ?? "") ?? .system
        includeIgnoredFiles = d.object(forKey: FolioDefaults.includeIgnoredFiles.key) as? Bool ?? false
    }

    // ⌘= / ⌘- / ⌘0 (browser/reader convention), mirrored in the View menu and
    // command palette. Bounds match the settings slider.
    func biggerText()  { bodyFontSize = min(24, bodyFontSize + 1) }
    func smallerText() { bodyFontSize = max(13, bodyFontSize - 1) }
    func resetTextSize() { bodyFontSize = 17 }

    var colorScheme: ColorScheme? {
        switch theme {
        // Frosted glass and Paper both have a light and a dark side, so they
        // follow the system rather than pinning an appearance.
        case .system, .frosted, .paper: return nil
        case .light:                    return .light
        case .dark:                     return .dark
        }
    }

    /// Frosted theme: a translucent vibrancy sidebar over a see-through window.
    var usesVibrantSidebar: Bool { theme == .frosted }
    var windowIsTranslucent: Bool { theme == .frosted }
    var paneBackground: Color? { theme == .paper ? Color(platform: Self.paper) : nil }
    var nsPaneBackground: PlatformColor { theme == .paper ? Self.paper : .pTextBackground }
    /// Top-bar (title-bar) tint; falls back to the standard window chrome color.
    var topBarBackground: Color { theme == .paper ? Color(platform: Self.paper) : Color(platform: .pWindowBackground) }
    var nsWindowBackground: PlatformColor? { theme == .paper ? Self.paper : nil }
    /// Sidebar tint — slightly separated from the page in Paper and Dark; nil = native sidebar material.
    var sidebarBackground: Color? {
        switch theme {
        case .paper: return Color(platform: Self.paperSidebar)
        case .dark:  return Color(white: 0.145)
        default:     return nil
        }
    }
    /// Background for floating surfaces (palettes, outline, backlinks): theme tint or material.
    var surfaceStyle: AnyShapeStyle {
        theme == .paper ? AnyShapeStyle(Color(platform: Self.paperSurface))
                        : AnyShapeStyle(.regularMaterial)
    }

    /// Tint for selection highlights across lists/palettes (sidebar, command palette,
    /// quick switcher, tags). Paper uses a warm tint so selections match the ground
    /// instead of a system-blue pop; other themes use the system accent.
    var selectionTint: Color { theme == .paper ? Color(platform: Self.paperSelection) : .accentColor }
    /// Background fill for a selected row, and the wash behind selected text —
    /// one color for both, so a selected row and a run of selected text can't drift.
    var selectionFill: Color {
        theme == .paper ? Color(platform: Self.paperSelectionFill) : Color.accentColor.opacity(0.20)
    }
    /// Body and dimmed text. Every theme but Paper's dark side resolves to the
    /// system label colors, so this is a no-op everywhere else.
    var nsTextColor: PlatformColor { theme == .paper ? Self.paperText : .pLabel }
    var nsSecondaryTextColor: PlatformColor {
        theme == .paper ? Self.paperSecondaryText : .pSecondaryLabel
    }
    /// Find matches, and the one the find bar is currently on. Paper highlights
    /// like a marker pen — opaque gold with dark ink — rather than the soft
    /// translucent wash the other themes use: on a warm ground a translucent
    /// yellow lands within a few points of the selection tint, and a find match
    /// and a selection mean different things.
    var findMatch: Highlight {
        theme == .paper ? Highlight(background: Self.paperFind, foreground: Self.paperInk)
                        : Highlight(background: .systemYellow.withAlphaComponent(0.4))
    }
    var findCurrentMatch: Highlight {
        theme == .paper ? Highlight(background: Self.paperFindCurrent, foreground: Self.paperInk)
                        : Highlight(background: .systemOrange.withAlphaComponent(0.9), foreground: .black)
    }
    /// Writing mode's `==highlight==` mark. Content the author marked, not
    /// transient UI, so it stays a soft wash that keeps the text's own color.
    var nsInlineHighlight: PlatformColor {
        theme == .paper ? Self.paperMark : .systemYellow.withAlphaComponent(0.30)
    }
    /// The caret, at full tint strength — the system's is derived from the accent
    /// color, which is the same blue the selection used to be. nil = system.
    var nsCaretColor: PlatformColor? { theme == .paper ? Self.paperSelection : nil }
    /// Selecting text inside a note, in the same tint the sidebar uses — the
    /// system blue read as a foreign object on the cream. nil = system selection
    /// color, which already matches every other theme's chrome.
    var nsSelectionHighlight: PlatformColor? {
        theme == .paper ? Self.paperSelectionFill : nil
    }

    // MARK: Paper palette
    //
    // One hue (~91° in OKLCh) at two lightnesses. The dark side is built fresh
    // rather than inverted: inverting the cream lands on a navy, because warmth
    // doesn't survive the flip.
    //
    // Counter-intuitively the dark side needs MORE absolute chroma than the light
    // one, not less — the eye loses chroma sensitivity as luminance falls, so the
    // first attempt at half the light side's chroma (C 0.010 vs 0.021) read as
    // plain charcoal on screen. These sit near C 0.030.

    private static let paper = PlatformColor.dynamic(
        light: rgb(250, 245, 230),      // cream
        dark:  rgb(40, 34, 17))
    /// Chrome sits *under* the page in both modes — that relationship, not the
    /// absolute lightness, is what makes the page read as a page on a desk. The
    /// dark step is twice the light one (OKLab ΔL 0.048 vs 0.024): the same
    /// separation costs more lightness when there is less of it to spend.
    private static let paperSidebar = PlatformColor.dynamic(
        light: rgb(245, 237, 214),
        dark:  rgb(28, 23, 8))
    /// Floating palettes and floaters. On the light side they can reuse the page
    /// (it is the lightest surface there is); on the dark side they have to lift
    /// off it, or a floater dissolves into the page behind it.
    private static let paperSurface = PlatformColor.dynamic(
        light: rgb(250, 245, 230),
        dark:  rgb(52, 45, 25))
    /// Body and dimmed text. The type carries most of a warm theme's temperature
    /// — it is the largest high-contrast area after the ground — so leaving it at
    /// system white is what made the first dark Paper read as merely tinted.
    /// The light side stays on the system labels, which track Increase Contrast.
    private static let paperText = PlatformColor.dynamic(
        light: .pLabel,
        dark:  rgb(229, 223, 207))      // 11.9:1 on the page
    private static let paperSecondaryText = PlatformColor.dynamic(
        light: .pSecondaryLabel,
        dark:  rgb(163, 158, 145))      // 5.9:1 on the page
    /// Selection tint at full strength (selected labels, match highlighting).
    private static let paperSelection = PlatformColor.dynamic(
        light: rgb(140, 102, 51),       // sepia
        dark:  rgb(224, 188, 122))      // lifted amber, same OKLCh chroma
    /// The same tint as a wash. Alpha is baked in per side rather than applied at
    /// the call site: a light ground takes a selection tinted *down* toward the
    /// hue and a dark ground one tinted *up*, and no single opacity serves both.
    ///
    /// The dark alpha is a deliberate compromise. Since the wash only sets a
    /// background and leaves each run's own color alone, anything light enough to
    /// see against the page also eats contrast from the light foregrounds sitting
    /// on it — a search over the warm hues found no colour that satisfies both.
    /// This is why AppKit's own dark selection overrides the foreground instead.
    /// 0.22 keeps body text (nearly all selected content) at 7.2:1 and the wash at
    /// 1.66:1 against the page — more visible than the light side's 1.44:1, to
    /// offset how much harder lightness steps are to see down here. Links are the
    /// one weak case at 2.6:1; at the 0.38 this started as they were 1.75:1.
    private static let paperSelectionFill = PlatformColor.dynamic(
        light: rgb(140, 102, 51, 0.28),
        dark:  rgb(224, 188, 122, 0.22))

    /// Find highlights. Opaque enough to read as a marker stroke at a glance,
    /// which is the one job they have; `paperInk` is what makes that legible.
    private static let paperFind = PlatformColor.dynamic(
        light: rgb(242, 201, 76, 0.55),
        dark:  rgb(255, 205, 60, 0.60))
    private static let paperFindCurrent = PlatformColor.dynamic(
        light: rgb(240, 150, 40, 0.95),
        dark:  rgb(255, 160, 40, 0.95))
    /// Warm near-black — the ink a highlighter leaves text readable in. Same on
    /// both sides: the wash under it is light in both.
    private static let paperInk = rgb(26, 18, 6)
    /// `==mark==`: a wash, not a stroke. Low enough that text keeps its color.
    private static let paperMark = PlatformColor.dynamic(
        light: rgb(230, 190, 70, 0.34),
        dark:  rgb(240, 200, 90, 0.24))

    private static func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> PlatformColor {
        PlatformColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }
}
