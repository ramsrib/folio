#if os(macOS)
import AppKit
import SwiftUI

extension NSAttributedString.Key {
    /// Block decoration to draw *behind* a paragraph (code card, callout, quote
    /// bar, divider rule). TextKit has no block-background concept, so a
    /// `DecoratedLayoutFragment` draws these under its own text. One paragraph
    /// per decorated block — lines inside a block are soft breaks.
    static let folioDecoration = NSAttributedString.Key("folioDecoration")
    /// Content index of a task's `[ ]` marker — click to toggle.
    static let folioCheckbox = NSAttributedString.Key("folioCheckbox")
    /// Heading anchor, so the outline can scroll to a heading.
    static let folioAnchor = NSAttributedString.Key("folioAnchor")
    /// Text equivalent for a range that renders as an attachment, so copying a
    /// selection that spans one yields something meaningful instead of U+FFFC.
    static let folioSource = NSAttributedString.Key("folioSource")
    /// Marks the newline *between* blocks (as opposed to a soft break inside a
    /// paragraph), so copied text gets a blank line where the layout shows a gap.
    static let folioBlockBreak = NSAttributedString.Key("folioBlockBreak")
}

/// What to paint behind a run of text.
enum BlockDecoration: Equatable {
    case code
    case callout(kind: String)
    case quote
    case divider
}

/// Builds the whole note as a single `NSAttributedString`.
///
/// This is the point of reading mode's architecture: one text stream means one
/// selection. Prose, headings, lists, tasks, quotes, callouts and code are real
/// text; only genuinely non-textual blocks (tables, the properties card, images)
/// become attachments, and selection still flows *through* those because an
/// attachment is one character in the same stream.
@MainActor
struct NoteTextRenderer {
    let bodySize: CGFloat
    let family: ReadingFont
    /// Upper bound for hosted block attachments (tables, the properties card).
    /// They also clamp against the real container width, so an unbounded value
    /// here simply means "as wide as the column".
    let contentWidth: CGFloat
    /// Body and dimmed text, from the theme — Paper's dark side warms both.
    var textColor: NSColor = .labelColor
    var secondaryTextColor: NSColor = .secondaryLabelColor
    var onOpenLink: @MainActor (URL) -> Bool = { _ in false }
    var onToggleTask: @MainActor (Int) -> Void = { _ in }

    private var lineSpacing: CGFloat { bodySize * Typography.lineSpacing }
    private var blockSpacing: CGFloat { bodySize * Typography.blockSpacing }
    private var listIndent: CGFloat { bodySize * Typography.listIndent }
    private var body: NSFont { family.nsFont(size: bodySize) }

    // MARK: Entry point

    func render(_ blocks: [Block]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // The properties card is chrome, not content: the block after it is the
        // top of the page and gets first-block spacing, or a title following the
        // card would pay its full section-break padding twice over.
        var firstContent = 0
        if let first = blocks.first, case .properties = first.kind { firstContent = 1 }
        for (i, block) in blocks.enumerated() {
            let piece = render(block, isFirst: i <= firstContent)
            out.append(piece)
            // Every block is its own paragraph; spacing comes from the paragraph
            // style, so the separator is a bare newline.
            if i < blocks.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.folioBlockBreak: true]))
            }
        }
        return out
    }

    private func render(_ block: Block, isFirst: Bool) -> NSAttributedString {
        switch block.kind {
        case let .properties(props):        return propertiesBlock(props)
        case let .heading(level, text, anchor): return heading(level, text, anchor, isFirst: isFirst)
        case let .paragraph(text):
            if block.quoteDepth > 0 { return quote(text, depth: block.quoteDepth) }
            return paragraph(text, listDepth: block.listContinuationDepth)
        case let .listItem(ordered, number, indent, text):
            return listItem(ordered: ordered, number: number, indent: indent, text: text)
        case let .task(checked, indent, text, checkboxIndex):
            return task(checked: checked, indent: indent, text: text, checkboxIndex: checkboxIndex)
        case let .quote(text):              return quote(text, depth: block.quoteDepth)
        case let .callout(kind, title, body): return callout(kind: kind, title: title, body: body)
        case let .code(language, text):     return code(language: language, text: text)
        case .divider:                      return divider()
        case let .image(alt, source):       return image(alt: alt, source: source)
        case let .table(headers, rows):     return table(headers: headers, rows: rows)
        }
    }

    // MARK: Paragraph styles

    private func style(_ configure: (NSMutableParagraphStyle) -> Void = { _ in }) -> NSParagraphStyle {
        let s = NSMutableParagraphStyle()
        s.lineSpacing = lineSpacing
        s.paragraphSpacing = blockSpacing
        configure(s)
        return s
    }

    /// Indented body style with a hanging indent, for lists and tasks: wrapped
    /// lines line up under the text, not under the bullet.
    private func hangingStyle(depth: Int, marker: CGFloat) -> NSParagraphStyle {
        style { s in
            let base = CGFloat(depth) * listIndent
            s.firstLineHeadIndent = base
            s.headIndent = base + marker
            s.tabStops = [NSTextTab(textAlignment: .left, location: base + marker)]
            s.defaultTabInterval = marker
        }
    }

    // MARK: Blocks

    private func heading(_ level: Int, _ text: String, _ anchor: Int, isFirst: Bool) -> NSAttributedString {
        let size = Typography.headingSize(level, body: bodySize)
        let font = Typography.headingFont(level, body: bodySize, family: family)
        let attr = inline(text, font: font)
        attr.addAttributes([
            .kern: Typography.tracking(forSize: size),
            .folioAnchor: anchor,
            .paragraphStyle: style { s in
                s.lineSpacing = Typography.headingLeading(level, body: bodySize)
                s.paragraphSpacingBefore = isFirst
                    ? 0 : bodySize * Typography.headingTopPadding(level: level)
            },
        ], range: attr.fullRange)
        return attr
    }

    private func paragraph(_ text: String, listDepth: Int? = nil) -> NSAttributedString {
        let attr = inline(text, font: body)
        attr.addAttribute(.paragraphStyle, value: style { s in
            if let listDepth {
                s.firstLineHeadIndent = CGFloat(listDepth + 1) * listIndent
                s.headIndent = s.firstLineHeadIndent
            }
        }, range: attr.fullRange)
        return attr
    }

    private func listItem(ordered: Bool, number: Int, indent: Int, text: String) -> NSAttributedString {
        let marker = ordered ? "\(number)." : "•"
        let out = NSMutableAttributedString(string: marker + "\t", attributes: [
            .font: body, .foregroundColor: secondaryTextColor,
        ])
        out.append(inline(text, font: body))
        out.addAttribute(.paragraphStyle, value: hangingStyle(depth: indent, marker: listIndent),
                         range: out.fullRange)
        return out
    }

    private func task(checked: Bool, indent: Int, text: String, checkboxIndex: Int) -> NSAttributedString {
        let label = inline(text, font: body)
        let box = TaskCheckboxAttachment(label: label.string, checked: checked,
                                         size: bodySize * 0.94, tint: secondaryTextColor) {
            onToggleTask(checkboxIndex)
        }
        let out = NSMutableAttributedString(attachment: box)
        // The checkbox character carries the click target and its copy text.
        out.addAttributes([.folioCheckbox: checkboxIndex,
                           .folioSource: checked ? "☑" : "☐"], range: out.fullRange)
        out.append(NSAttributedString(string: "\t", attributes: [.font: body]))

        if checked {
            label.addAttributes([
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .foregroundColor: secondaryTextColor,
            ], range: label.fullRange)
        }
        out.append(label)
        out.addAttribute(.paragraphStyle, value: hangingStyle(depth: indent, marker: listIndent),
                         range: out.fullRange)
        return out
    }

    private func quote(_ text: String, depth: Int) -> NSAttributedString {
        let attr = inline(text, font: body, color: secondaryTextColor)
        attr.addAttributes([
            .folioDecoration: BlockDecoration.quote.boxed,
            .paragraphStyle: style { s in
                s.firstLineHeadIndent = CGFloat(depth) * listIndent
                s.headIndent = s.firstLineHeadIndent
            },
        ], range: attr.fullRange)
        return attr
    }

    private func callout(kind: String, title: String, body bodyText: String) -> NSAttributedString {
        let size = bodySize * Typography.callout
        let out = NSMutableAttributedString()
        if let icon = symbolAttachment(CalloutAppearance.resolve(kind).symbol, size: size,
                                       tint: CalloutAppearance.resolve(kind).tint) {
            let marked = NSMutableAttributedString(attributedString: icon)
            marked.addAttribute(.folioSource, value: "", range: marked.fullRange)   // pure decoration
            out.append(marked)
            out.append(NSAttributedString(string: " ", attributes: [.font: body]))
        }
        out.append(inline(title, font: family.nsFont(size: size, weight: .semibold)))
        if !bodyText.isEmpty {
            out.append(NSAttributedString(string: Self.softBreak, attributes: [.font: body]))
            out.append(inline(bodyText, font: family.nsFont(size: size)))
        }
        let inset = bodySize * 0.7
        out.addAttributes([
            .folioDecoration: BlockDecoration.callout(kind: kind).boxed,
            .paragraphStyle: style { s in
                s.firstLineHeadIndent = inset
                s.headIndent = inset
                s.paragraphSpacingBefore = inset * 0.6
                s.paragraphSpacing = blockSpacing + inset * 0.6
            },
        ], range: out.fullRange)
        return out
    }

    private func code(language: String, text: String) -> NSAttributedString {
        let size = bodySize * Typography.codeBlock
        let out = withSoftBreaks(NSMutableAttributedString(
            attributedString: CodeHighlighter.highlightNS(text, language: language, size: size)))
        let inset = bodySize * 0.7
        out.addAttributes([
            .folioDecoration: BlockDecoration.code.boxed,
            .paragraphStyle: style { s in
                // Code wraps rather than scrolling: a horizontally scrolling island
                // inside one text stream would be a selection dead-zone, and code
                // is the thing people copy most.
                s.lineSpacing = size * 0.3
                // One paragraph with soft breaks, so `headIndent` reaches every
                // source line after the first, not just wrapped ones — a hanging
                // indent would push line 2 of the code right of line 1. Flush it is.
                s.firstLineHeadIndent = inset
                s.headIndent = inset
                s.tailIndent = -inset
                s.paragraphSpacingBefore = inset * 0.7
                s.paragraphSpacing = blockSpacing + inset * 0.7
            },
        ], range: out.fullRange)
        return out
    }

    /// A blank line carrying the rule; its fragment strikes it through the middle.
    private func divider() -> NSAttributedString {
        NSAttributedString(string: " ", attributes: [
            .font: body,
            .folioSource: "———",
            .folioDecoration: BlockDecoration.divider.boxed,
            .paragraphStyle: style { s in
                s.paragraphSpacingBefore = blockSpacing * 0.5
                s.paragraphSpacing = blockSpacing * 1.5
            },
        ])
    }

    private func image(alt: String, source: String) -> NSAttributedString {
        let wiki = alt.isEmpty && NoteImageReference(source, wiki: true).width != nil
        let raw = wiki ? "![[\(source)]]" : "![\(alt)](\(source))"
        let attachment = inlineImage(alt: alt, source: source, raw: raw, wiki: wiki)
        attachment.addAttribute(.paragraphStyle, value: style(), range: attachment.fullRange)
        return attachment
    }

    private func inlineImage(alt: String, source: String, raw: String, wiki: Bool,
                             link: URL? = nil) -> NSMutableAttributedString {
        let reference = NoteImageReference(source, wiki: wiki)
        let attachment = ScaledImageAttachment(reference: reference, label: alt.isEmpty ? reference.path : alt,
                                               font: body, color: secondaryTextColor)
        let out = NSMutableAttributedString(attachment: attachment)
        var attributes: [NSAttributedString.Key: Any] = [.folioSource: raw, .font: body]
        if let link { attributes[.link] = link }
        out.addAttributes(attributes, range: out.fullRange)
        return out
    }

    // Foundation drops the image URL inside a Markdown link. Pass a temporary
    // token through its inline parser so a linked image keeps both destinations.
    //
    // The destination matches one character (or one balanced paren group) per
    // repetition. `(?:[^\s()]+|…)+` nests one `+` inside another, so a URL
    // with no closing `)` made the engine try every way of splitting it:
    // exponential in its length, a hang on the main thread for a 40-char URL.
    nonisolated static let imageMarkup = try! NSRegularExpression(
        pattern: #"(?<!\\)!\[\[([^\]\n]+)\]\]|(?<!\\)!\[([^\]\n]*)\]\((<[^>\n]+>|(?:[^\s()]|\([^()\n]*\))+)(?:[ \t]+["'][^\n]*?["'])?\)"#)
    private static let imageToken = try! NSRegularExpression(pattern: "\u{E000}([0-9]+)\u{E001}")

    // MARK: Hosted blocks

    private func table(headers: [String], rows: [[String]]) -> NSAttributedString {
        let table = TableBlockView(headers: headers, rows: rows, bodySize: bodySize)
        return hosted(table, measuring: AnyView(table.grid),
                      source: MarkdownSource.table(headers: headers, rows: rows))
    }

    private func propertiesBlock(_ props: [Prop]) -> NSAttributedString {
        hosted(PropertiesBlockView(props: props),
               source: MarkdownSource.properties(props))
    }

    /// Embed a SwiftUI view as a block-level attachment. It sits in the text
    /// stream as one character, so a selection can run straight through it.
    private func hosted<V: View>(_ view: V, measuring: AnyView? = nil, source: String) -> NSAttributedString {
        let attachment = HostedBlockAttachment(rootView: AnyView(view),
                                               measureView: measuring,
                                               width: contentWidth,
                                               onOpenLink: onOpenLink)
        let out = NSMutableAttributedString(attachment: attachment)
        out.addAttributes([
            .folioSource: source,
            .paragraphStyle: style(),
        ], range: out.fullRange)
        return out
    }

    // MARK: Inline

    /// Newline that breaks the line *without* ending the paragraph.
    ///
    /// A block's text can contain newlines — a hard-wrapped paragraph with
    /// `preserveLineBreaks` on, the lines of a code fence, a callout's title and
    /// body. SwiftUI's `Text` treats those as soft breaks, but TextKit treats a
    /// literal `\n` as a paragraph terminator, which would fire `paragraphSpacing`
    /// after every wrapped source line and blow the note apart. U+2028 is the
    /// line separator that breaks a line inside one paragraph.
    private static let softBreak = "\u{2028}"

    private func withSoftBreaks(_ attributed: NSMutableAttributedString) -> NSMutableAttributedString {
        attributed.mutableString.replaceOccurrences(
            of: "\n", with: Self.softBreak, options: [], range: attributed.fullRange)
        return attributed
    }

    /// Map the shared cached parse onto the font and colors of this block.
    /// Images are masked with private-use tokens before the parse, so the cached
    /// parse stays text-only and each token becomes an image attachment here.
    private func inline(_ raw: String, font: NSFont, color: NSColor? = nil) -> NSMutableAttributedString {
        let images = raw.contains("![")
            ? Self.imageMarkup.matches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length))
            : []
        let source: String
        if images.isEmpty {
            source = raw
        } else {
            let masked = NSMutableString(string: raw)
            for (index, match) in images.enumerated().reversed() {
                masked.replaceCharacters(in: match.range, with: "\u{E000}\(index)\u{E001}")
            }
            source = masked as String
        }
        let parsed = InlineMarkdown.parsed(source)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color ?? textColor]
            if run.foregroundColor == InlineMarkdown.tagColor {
                attrs[.foregroundColor] = NSColor.controlAccentColor.withAlphaComponent(0.85)
            }

            if intent.contains(.code) {
                attrs[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize * Typography.inlineCode,
                                                           weight: .regular)
                attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.06)
            } else {
                var traits: NSFontTraitMask = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
                if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
                attrs[.font] = traits.isEmpty
                    ? font : NSFontManager.shared.convert(font, toHaveTrait: traits)
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor.controlAccentColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let source = run.imageURL {
                out.append(inlineImage(alt: text, source: source.absoluteString,
                                       raw: "![\(text)](\(source.absoluteString))", wiki: false, link: run.link))
                continue
            }
            guard !images.isEmpty else {
                out.append(NSAttributedString(string: text, attributes: attrs))
                continue
            }
            let runText = text as NSString
            let original = raw as NSString
            var start = 0
            for token in Self.imageToken.matches(in: text, range: NSRange(location: 0, length: runText.length)) {
                guard let index = Int(runText.substring(with: token.range(at: 1))),
                      images.indices.contains(index) else { continue }
                let match = images[index]
                let image = original.substring(with: match.range)
                let before = NSRange(location: start, length: token.range.location - start)
                out.append(NSAttributedString(string: runText.substring(with: before), attributes: attrs))
                if intent.contains(.code) {
                    out.append(NSAttributedString(string: image, attributes: attrs))
                } else if match.range(at: 1).location != NSNotFound {
                    out.append(inlineImage(alt: "", source: original.substring(with: match.range(at: 1)),
                                           raw: image, wiki: true, link: run.link))
                } else {
                    out.append(inlineImage(alt: original.substring(with: match.range(at: 2)),
                                           source: original.substring(with: match.range(at: 3)),
                                           raw: image, wiki: false, link: run.link))
                }
                start = NSMaxRange(token.range)
            }
            out.append(NSAttributedString(string: runText.substring(from: start), attributes: attrs))
        }
        return withSoftBreaks(out)
    }

    /// An SF Symbol as an inline attachment, baseline-aligned with the text.
    private func symbolAttachment(_ name: String, size: CGFloat, tint: NSColor) -> NSAttributedString? {
        guard let raw = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(.init(paletteColors: [tint]))
        guard let image = raw.withSymbolConfiguration(config) else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Sit the glyph on the text baseline rather than the line bottom.
        attachment.bounds = NSRect(x: 0, y: -size * 0.15,
                                   width: image.size.width, height: image.size.height)
        return NSAttributedString(attachment: attachment)
    }

}

// MARK: - Plumbing

extension NSAttributedString {
    var fullRange: NSRange { NSRange(location: 0, length: length) }
}

/// A native checkbox gives assistive technology a label, value and press action.
@MainActor
final class TaskCheckboxAttachment: NSTextAttachment {
    let label: String
    let checked: Bool
    let toggle: @MainActor () -> Void
    weak var liveProvider: NSTextAttachmentViewProvider?

    init(label: String, checked: Bool, size: CGFloat, tint: NSColor, toggle: @escaping @MainActor () -> Void) {
        self.label = label.isEmpty ? "Task" : label
        self.checked = checked
        self.toggle = toggle
        super.init(data: nil, ofType: nil)
        allowsTextAttachmentView = true

        let symbol = checked ? "checkmark.square.fill" : "square"
        let state = checked ? "Checked" : "Unchecked"
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(.init(paletteColors: [checked ? .controlAccentColor : tint]))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: "\(self.label), \(state)")?
            .withSymbolConfiguration(configuration)
        let width = max(16, size)
        bounds = NSRect(x: 0, y: -size * 0.15, width: width, height: width)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override func viewProvider(for parentView: NSView?, location: NSTextLocation,
                               textContainer: NSTextContainer?) -> NSTextAttachmentViewProvider? {
        TaskCheckboxViewProvider(textAttachment: self, parentView: parentView,
                                 textLayoutManager: textContainer?.textLayoutManager, location: location)
    }
}

@MainActor
private final class TaskCheckboxViewProvider: NSTextAttachmentViewProvider {
    nonisolated override func loadView() {
        // The reader's main-actor NSTextView installs the provider; the alias is used only inside the synchronous actor check.
        nonisolated(unsafe) let provider = self
        MainActor.assumeIsolated {
            guard let checkbox = provider.textAttachment as? TaskCheckboxAttachment else { return }
            let button = ReaderTaskButton(checkboxWithTitle: "", target: provider, action: #selector(toggle))
            button.state = checkbox.checked ? .on : .off
            button.controlSize = .small
            button.refusesFirstResponder = true
            button.setAccessibilityRole(.checkBox)
            button.setAccessibilityLabel(checkbox.label)
            button.setAccessibilityValue(NSNumber(value: checkbox.checked ? 1 : 0))
            provider.view = button
            checkbox.liveProvider = provider
        }
    }

    @objc private func toggle(_ sender: NSButton) {
        guard let checkbox = textAttachment as? TaskCheckboxAttachment else { return }
        // Keep the displayed state tied to the note, including on read-only tabs.
        sender.state = checkbox.checked ? .on : .off
        checkbox.toggle()
    }
}

private final class ReaderTaskButton: NSButton {
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
}

/// An image that fits the column it lands in, measured at layout time rather than
/// baked in at render time — so it follows a window resize or the full-width
/// setting without re-rendering the note. Never upscales past its natural size.
final class ScaledImageAttachment: NSTextAttachment {
    let reference: NoteImageReference
    let label: String
    private let placeholder: NSImage

    init(reference: NoteImageReference, label: String, font: NSFont, color: NSColor) {
        self.reference = reference
        self.label = label
        let text = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        placeholder = NSImage(size: NSSize(width: min(350, max(1, ceil(size.width))),
                                           height: max(1, ceil(size.height))), flipped: false) { rect in
            text.draw(in: rect)
            return true
        }
        super.init(data: nil, ofType: nil)
        placeholder.accessibilityDescription = label
        image = placeholder
    }

    func display(_ decoded: CGImage?) {
        if let decoded {
            let rendered = NSImage(cgImage: decoded, size: .zero)
            rendered.accessibilityDescription = label
            image = rendered
        } else {
            image = placeholder
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                   position: CGPoint) -> CGRect {
        scaledBounds(container: textContainer, line: proposedLineFragment)
    }

    override func attachmentBounds(for textContainer: NSTextContainer?,
                                   proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint,
                                   characterIndex charIndex: Int) -> CGRect {
        scaledBounds(container: textContainer, line: lineFrag)
    }

    private func scaledBounds(container: NSTextContainer?, line: CGRect) -> CGRect {
        guard let size = image?.size, size.width > 0 else { return .zero }
        let available = max(min(line.width, container?.size.width ?? line.width), 1)
        let requested = image === placeholder ? size.width : reference.width ?? size.width
        let scale = min(available, requested) / size.width
        return CGRect(x: 0, y: 0,
                      width: (size.width * scale).rounded(),
                      height: (size.height * scale).rounded())
    }
}

/// `NSAttributedString` attribute values must be objects; box the enum.
extension BlockDecoration {
    var boxed: NSObject { DecorationBox(self) }
}

final class DecorationBox: NSObject {
    let value: BlockDecoration
    init(_ value: BlockDecoration) { self.value = value }
    override func isEqual(_ object: Any?) -> Bool {
        (object as? DecorationBox)?.value == value
    }
    override var hash: Int { String(describing: value).hashValue }
}

/// Markdown source for blocks that render as attachments, so copying a selection
/// that spans one yields text rather than a hole.
enum MarkdownSource {
    static func table(headers: [String], rows: [[String]]) -> String {
        var lines = ["| " + headers.joined(separator: " | ") + " |"]
        lines.append("| " + headers.map { _ in "---" }.joined(separator: " | ") + " |")
        for row in rows { lines.append("| " + row.joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n")
    }

    static func properties(_ props: [Prop]) -> String {
        props.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }
}
#endif
