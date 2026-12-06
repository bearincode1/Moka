import AppKit
import IDEmCore
import IDEmEditor
import IDEmSyntax

extension NSAttributedString.Key {
    /// Inline `code`: drawn as a rounded pill behind the glyphs.
    static let idemPill = NSAttributedString.Key("idem.pill")
    /// Fenced code block: one rounded panel behind all of its lines.
    static let idemBlock = NSAttributedString.Key("idem.block")
    /// Block quote: a vertical bar in the left margin.
    static let idemQuote = NSAttributedString.Key("idem.quote")
}

/// Token colours of the active editor theme as dynamic colours, so highlighted code follows theme and appearance.
enum SyntaxPalette {
    static func color(_ kind: TokenKind) -> NSColor {
        NSColor(name: nil) { ap in
            let t = EditorTheme.current(for: ap)
            return t.colors[kind] ?? t.foreground
        }
    }
    static let foreground = NSColor(name: nil) { ap in EditorTheme.current(for: ap).foreground }

    /// The IDEmSyntax language for a Markdown fence tag (languages without their own lexer use the closest C-family one).
    static func language(forFence tag: String) -> Language {
        switch tag.lowercased().split(separator: " ").first.map(String.init) ?? "" {
        case "swift": return .swift
        case "php": return .php
        case "js", "javascript", "jsx", "mjs", "node": return .javascript
        case "ts", "typescript", "tsx": return .typescript
        case "py", "python": return .python
        case "json", "jsonc": return .json
        case "yaml", "yml": return .yaml
        case "sh", "bash", "zsh", "shell", "console", "fish": return .shell
        case "sql", "mysql", "postgres", "postgresql": return .sql
        case "html", "htm", "vue": return .html
        case "css", "scss", "less": return .css
        case "xml", "svg": return .xml
        case "md", "markdown": return .markdown
        case "twig": return .twig
        case "blade": return .blade
        case "java", "kotlin", "kt", "groovy", "gradle", "c", "cpp", "c++", "h", "cs", "csharp", "go", "rust", "rs", "dart", "scala":
            return .typescript
        default: return .plain
        }
    }

    static func highlight(_ code: String, language: Language, font: NSFont) -> NSMutableAttributedString {
        let out = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: foreground])
        guard language != .plain, (code as NSString).length < 200_000 else { return out }
        let hl = SyntaxHighlighter(language: language)
        hl.reset(text: code as NSString)
        for t in hl.tokens(in: NSRange(location: 0, length: (code as NSString).length)) where t.kind != .plain {
            out.addAttribute(.foregroundColor, value: color(t.kind), range: t.range)
        }
        return out
    }
}

/// Draws the rounded backgrounds of inline code, code blocks and the quote bar.
final class RichLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let tc = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        storage.enumerateAttribute(.idemBlock, in: chars, options: []) { v, r, _ in
            guard v != nil else { return }
            var union = NSRect.null
            enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: r, actualCharacterRange: nil)) { _, used, _, _, _ in
                union = union.union(used)
            }
            guard !union.isNull else { return }
            let rect = NSRect(x: origin.x, y: origin.y + union.minY - 8, width: tc.size.width, height: union.height + 16)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
            TX.codeBlock.setFill(); path.fill()
            TX.border.setStroke(); path.lineWidth = 1; path.stroke()
        }

        storage.enumerateAttribute(.idemQuote, in: chars, options: []) { v, r, _ in
            guard v != nil else { return }
            var union = NSRect.null
            enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: r, actualCharacterRange: nil)) { _, used, _, _, _ in
                union = union.union(used)
            }
            guard !union.isNull else { return }
            TX.quoteBar.setFill()
            NSBezierPath(roundedRect: NSRect(x: origin.x, y: origin.y + union.minY, width: 4, height: union.height), xRadius: 2, yRadius: 2).fill()
        }

        storage.enumerateAttribute(.idemPill, in: chars, options: []) { v, r, _ in
            guard v != nil else { return }
            let font = (storage.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont) ?? .monospacedSystemFont(ofSize: UI.Font.body, weight: .regular) // font-sweep: allow code block fallback font
            let g = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: g) { frag, _, _, fragGlyphs, _ in
                let sub = NSIntersectionRange(g, fragGlyphs)
                guard sub.length > 0 else { return }
                let b = self.boundingRect(forGlyphRange: sub, in: tc)
                let baseline = frag.minY + self.location(forGlyphAt: sub.location).y
                let h = font.ascender - font.descender + 5
                // Padding is only as wide as the kern MarkdownRenderer.spacePills left on each side.
                let endKern = (storage.attribute(.kern, at: min(NSMaxRange(r) - 1, storage.length - 1), effectiveRange: nil) as? CGFloat) ?? 0
                let startKern = r.location > 0 ? ((storage.attribute(.kern, at: r.location - 1, effectiveRange: nil) as? CGFloat) ?? 0) : 0
                let padL = startKern > 0 ? UI.Space.xs : 1.5, padR = endKern > 0 ? UI.Space.xs : 1.5
                let rect = NSRect(x: origin.x + b.minX - padL, y: origin.y + baseline - font.ascender - 2.5, width: b.width - endKern + padL + padR, height: h)
                TX.codePill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill()
            }
        }
    }
}

/// Selectable, never editable rich text that sizes itself to its width. Clicking selects text or follows a link;
/// it never swaps the attributed string, so formatting survives clicks (unlike a selectable NSTextField, whose field
/// editor replaces the attributes with plain text on focus).
@MainActor final class TextBlock: NSTextView {
    var onLink: ((URL) -> Void)?
    /// Kept for source compatibility with label call sites; wrapping is unlimited.
    var maximumNumberOfLines = 0
    private var baseFont = UI.Font.ui(UI.Font.base)
    private var baseColor: NSColor = TX.text
    private var shownWidth: CGFloat = 0

    init() {
        let storage = NSTextStorage()
        let lm = RichLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = true
        storage.addLayoutManager(lm)
        lm.addTextContainer(tc)
        super.init(frame: .zero, textContainer: tc)
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        isAutomaticLinkDetectionEnabled = false
        allowsUndo = false
        translatesAutoresizingMaskIntoConstraints = false
        linkTextAttributes = [.foregroundColor: TX.accent, .cursor: NSCursor.pointingHand]
        delegate = self
        setContentHuggingPriority(.init(250), for: .horizontal)
        setContentCompressionResistancePriority(.init(250), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var storageIsPlain = true
    override var font: NSFont? { get { baseFont } set { baseFont = newValue ?? UI.Font.ui(UI.Font.base) } }
    override var textColor: NSColor? { get { baseColor } set { baseColor = newValue ?? TX.text; if storageIsPlain { restyle() } } }

    /// NSTextField-style API used by the transcript items.
    var stringValue: String {
        get { string }
        set {
            storageIsPlain = true
            textStorage?.setAttributedString(NSAttributedString(string: newValue, attributes: [.font: baseFont, .foregroundColor: baseColor]))
            invalidateIntrinsicContentSize()
        }
    }
    var attributedStringValue: NSAttributedString {
        get { attributedString() }
        set {
            storageIsPlain = false
            textStorage?.setAttributedString(newValue)
            invalidateIntrinsicContentSize()
        }
    }
    private func restyle() { textStorage?.addAttribute(.foregroundColor, value: baseColor, range: NSRange(location: 0, length: textStorage?.length ?? 0)) }

    override var intrinsicContentSize: NSSize {
        guard let lm = layoutManager, let tc = textContainer else { return super.intrinsicContentSize }
        let w = bounds.width > 1 ? bounds.width : 320
        if tc.size.width != w { tc.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude) }
        lm.ensureLayout(for: tc)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(lm.usedRect(for: tc).height))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - shownWidth) > 0.5
        super.setFrameSize(newSize)
        if changed { shownWidth = newSize.width; invalidateIntrinsicContentSize() }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

extension TextBlock: NSTextViewDelegate {
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url else { return false }
        if let onLink { onLink(url); return true }
        NSWorkspace.shared.open(url)
        return true
    }
}
