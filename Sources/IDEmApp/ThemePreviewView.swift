import AppKit
import SwiftUI
import IDEmCore
import IDEmSyntax
import IDEmEditor

/// A miniature IDE window drawn entirely from one (completed) theme: tool stripe, project list, tab strip, gutter and a
/// PHP snippet highlighted by the real lexer. Islands and the backdrop are drawn when the theme's style asks for them.
final class ThemePreviewView: NSView {
    var theme: Theme {
        didSet { guard theme != oldValue else { return }; snippet = Self.highlight(theme); needsDisplay = true }
    }
    /// The highlighted snippet, recoloured whenever `theme` changes.
    private(set) var snippet: NSAttributedString

    static let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular) // font-sweep: allow code sample in theme preview
    static let code = """
    <?php
    namespace App\\Http;

    /** Lists a team's users. */
    #[Route('/users')]
    final class Users
    {
        private const PAGE = 25;

        public function index(int $id)
        {
            $team = $this->find($id);
            // One page at a time.
            return array_slice(
                $team->users, 0, self::PAGE);
        }
    }
    """

    init(theme: Theme) {
        self.theme = theme
        snippet = Self.highlight(theme)
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 300))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    static func highlight(_ theme: Theme) -> NSAttributedString {
        let et = theme.editorTheme
        let out = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: et.foreground])
        let h = SyntaxHighlighter(language: .php)
        let ns = code as NSString
        h.reset(text: ns)
        for tok in h.tokens(in: NSRange(location: 0, length: ns.length)) {
            if let c = et.colors[tok.kind] { out.addAttribute(.foregroundColor, value: c, range: tok.range) }
        }
        return out
    }

    private func color(_ dict: [String: String], _ key: String, _ fallback: NSColor = .gray) -> NSColor {
        dict[key].flatMap(ThemeColor.parse) ?? fallback
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = theme.chrome, e = theme.editor, style = theme.style
        let panel = color(c, "panel"), editorBG = color(e, "background"), border = color(c, "border")
        let text = color(c, "text"), secondary = color(c, "secondaryText"), accent = color(c, "accent")
        let islands = style.islands
        let gap: CGFloat = islands ? CGFloat(max(0, min(style.gap, 12))) * 0.6 : 0
        let radius: CGFloat = islands ? CGFloat(max(0, min(style.cornerRadius, 16))) * 0.6 : 0
        let toolPanel: NSColor = {
            guard islands, style.distinctToolWindowBackground else { return panel }
            return (theme.isDark ? panel.blended(withFraction: 0.03, of: .white) : panel.blended(withFraction: 0.03, of: .black)) ?? panel
        }()

        // Window backdrop (islands) or plain panel.
        (islands ? (style.windowBackground.flatMap(ThemeColor.parse) ?? panel) : panel).setFill()
        bounds.fill()

        func surface(_ r: NSRect, _ fill: NSColor) {
            fill.setFill()
            if islands { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill() } else { r.fill() }
        }
        func line(_ r: NSRect) { if !islands { border.setFill(); r.fill() } }
        func label(_ s: String, _ p: NSPoint, _ col: NSColor, size: CGFloat = 10, weight: NSFont.Weight = .regular) {
            (s as NSString).draw(at: p, withAttributes: [.font: UI.Font.ui(size, weight), .foregroundColor: col])
        }

        let b = bounds
        // Tool stripe
        let stripe = NSRect(x: b.minX + gap, y: b.minY + gap, width: 22, height: b.height - 2 * gap)
        surface(stripe, panel)
        for i in 0..<3 {
            (i == 0 ? accent : secondary).setFill()
            NSBezierPath(roundedRect: NSRect(x: stripe.minX + 6, y: stripe.minY + 8 + CGFloat(i) * 20, width: 10, height: 10), xRadius: 2, yRadius: 2).fill()
        }
        line(NSRect(x: stripe.maxX, y: b.minY, width: 1, height: b.height))

        // Project tool window
        let tool = NSRect(x: stripe.maxX + max(gap, 1), y: b.minY + gap, width: 84, height: b.height - 2 * gap)
        surface(tool, toolPanel)
        label("Project", NSPoint(x: tool.minX + 8, y: tool.minY + 5), secondary, size: 9, weight: .semibold)
        let rows = ["app", "Http", "Users.php", "Team.php", "routes.php"]
        for (i, r) in rows.enumerated() {
            let y = tool.minY + 22 + CGFloat(i) * 17
            if i == 2 {
                color(c, "treeSelection").setFill()
                NSRect(x: tool.minX + 2, y: y - 1, width: tool.width - 4, height: 16).fill()
            } else if i == 3 {
                color(c, "hover").setFill()
                NSRect(x: tool.minX + 2, y: y - 1, width: tool.width - 4, height: 16).fill()
            }
            label(r, NSPoint(x: tool.minX + 8 + CGFloat(min(i, 2)) * 6, y: y), text)
        }
        line(NSRect(x: tool.maxX, y: b.minY, width: 1, height: b.height))

        // Editor: tab strip, gutter, code
        let ed = NSRect(x: tool.maxX + max(gap, 1), y: b.minY + gap, width: b.maxX - gap - tool.maxX - max(gap, 1), height: b.height - 2 * gap)
        surface(ed, editorBG)
        NSGraphicsContext.saveGraphicsState()
        if islands { NSBezierPath(roundedRect: ed, xRadius: radius, yRadius: radius).addClip() } else { NSBezierPath(rect: ed).addClip() }
        let tabs = NSRect(x: ed.minX, y: ed.minY, width: ed.width, height: 22)
        panel.setFill(); tabs.fill()
        let tab = NSRect(x: tabs.minX, y: tabs.minY, width: 70, height: tabs.height)
        color(c, "selected").setFill(); tab.fill()
        accent.setFill(); NSRect(x: tab.minX, y: tab.maxY - 2, width: tab.width, height: 2).fill()
        label("Users.php", NSPoint(x: tab.minX + 8, y: tab.minY + 5), text)
        line(NSRect(x: tabs.minX, y: tabs.maxY - 1, width: tabs.width, height: 1))

        let lineH: CGFloat = 12, gutterW: CGFloat = 24
        let charW = ("m" as NSString).size(withAttributes: [.font: Self.font]).width
        let codeTop = tabs.maxY + 4
        color(e, "gutterBackground", editorBG).setFill()
        NSRect(x: ed.minX, y: tabs.maxY, width: gutterW, height: ed.maxY - tabs.maxY).fill()
        let lines = snippet.string.components(separatedBy: "\n")
        let currentLine = 11, selectedLine = 13
        var offset = 0
        for (i, l) in lines.enumerated() {
            let y = codeTop + CGFloat(i) * lineH
            if i == currentLine {
                color(e, "currentLine").setFill()
                NSRect(x: ed.minX + gutterW, y: y, width: ed.width - gutterW, height: lineH).fill()
            }
            if i == selectedLine {
                color(e, "selection").setFill()
                NSRect(x: ed.minX + gutterW + 4 + charW * 8, y: y, width: charW * 11, height: lineH).fill()
            }
            let num = "\(i + 1)" as NSString
            let numAttrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color(e, i == currentLine ? "gutterCurrentText" : "gutterText")]
            num.draw(at: NSPoint(x: ed.minX + gutterW - 4 - num.size(withAttributes: numAttrs).width, y: y), withAttributes: numAttrs)
            snippet.attributedSubstring(from: NSRange(location: offset, length: (l as NSString).length))
                .draw(at: NSPoint(x: ed.minX + gutterW + 4, y: y))
            offset += (l as NSString).length + 1
        }
        // Change markers in the gutter
        color(e, "modifiedColor").setFill(); NSRect(x: ed.minX + gutterW - 3, y: codeTop + 11 * lineH, width: 2, height: lineH).fill()
        color(e, "addedColor").setFill(); NSRect(x: ed.minX + gutterW - 3, y: codeTop + 12 * lineH, width: 2, height: lineH).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Hosts a `ThemePreviewView` in SwiftUI (the view is owned by the editor model, which updates its theme).
struct ThemePreview: NSViewRepresentable {
    let view: ThemePreviewView
    func makeNSView(context: Context) -> ThemePreviewView { view }
    func updateNSView(_ nsView: ThemePreviewView, context: Context) {}
}
