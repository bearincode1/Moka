import AppKit

/// Turns a window's existing surfaces into JetBrains-style islands: rounded surfaces separated by gaps over a backdrop.
/// It restyles the views in place (no wrapper views), so split views keep their arranged subviews, and `apply` with
/// `islands == false` restores exactly what was there before.
@MainActor
public final class IslandLayout {
    private let backdrop: ThemedView
    private let chrome: [ThemedView]
    private let splits: [ThemedSplitView]
    private let toolIslands: [ThemedView]
    private let editorIslands: [ThemedView]
    private let edges: [(NSLayoutConstraint, CGFloat)]
    private var originalFills: [ObjectIdentifier: (ChromeTheme) -> NSColor] = [:]
    private var originalConstants: [CGFloat]
    private var originalBorders: [ObjectIdentifier: [Bool]] = [:]
    public private(set) var isOn = false
    /// The gap between the islands while they are on (0 otherwise).
    public private(set) var gap: CGFloat = 0

    /// - Parameters:
    ///   - backdrop: the window's content view; filled with the backdrop colour when islands are on.
    ///   - chrome: views that sit on the backdrop (stripes, status bar) and take its colour.
    ///   - splits: split views whose dividers become gaps.
    ///   - toolIslands / editorIslands: the rounded surfaces.
    ///   - edges: constraints between the islands' outer split view and the window chrome, with the sign that moves inward.
    public init(backdrop: ThemedView, chrome: [ThemedView], splits: [ThemedSplitView], toolIslands: [ThemedView],
                editorIslands: [ThemedView], edges: [(NSLayoutConstraint, CGFloat)]) {
        self.backdrop = backdrop; self.chrome = chrome; self.splits = splits
        self.toolIslands = toolIslands; self.editorIslands = editorIslands; self.edges = edges
        originalConstants = edges.map { $0.0.constant }
        for v in [backdrop] + chrome + toolIslands + editorIslands { originalFills[ObjectIdentifier(v)] = v.fill }
        for v in chrome { originalBorders[ObjectIdentifier(v)] = [v.topBorder, v.bottomBorder, v.leftBorder, v.rightBorder] }
    }

    /// The colour of tool-window islands. Folio II: the theme's navigation surface (`chrome.panel`) when `distinct`
    /// and the theme sets one apart from the editor; otherwise the editor colour, 3% lighter (dark) or darker (light).
    public static func toolColor(editor: NSColor, panel: NSColor? = nil, dark: Bool, distinct: Bool) -> NSColor {
        guard distinct else { return editor }
        if let panel, panel != editor { return panel }
        let e = editor.usingColorSpace(.sRGB) ?? editor
        return e.blended(withFraction: 0.03, of: dark ? .white : .black) ?? e
    }

    /// Applies `style` (already resolved with the settings overrides) using the colours of `theme` (a completed theme).
    public func apply(_ style: ThemeStyle, theme: Theme) {
        guard style.islands else { restore(); return }
        isOn = true
        gap = CGFloat(style.gap)
        let chromeTheme = theme.chromeTheme
        let backdropColor = style.windowBackground.flatMap(ThemeColor.parse) ?? chromeTheme.panel
        let tool = Self.toolColor(editor: chromeTheme.editor, panel: chromeTheme.panel, dark: theme.isDark, distinct: style.distinctToolWindowBackground)
        let radius = CGFloat(style.cornerRadius)
        backdrop.fill = { _ in backdropColor }
        for v in chrome {
            v.fill = { _ in backdropColor }
            v.topBorder = false; v.bottomBorder = false; v.leftBorder = false; v.rightBorder = false
        }
        for v in toolIslands { v.fill = { _ in tool }; v.cornerRadius = radius }
        for v in editorIslands { v.fill = originalFills[ObjectIdentifier(v)]!; v.cornerRadius = radius }
        for (i, e) in edges.enumerated() { e.0.constant = originalConstants[i] + e.1 * gap }
        for s in splits { s.islandGap = gap }
    }

    private func restore() {
        isOn = false
        gap = 0
        for v in [backdrop] + chrome + toolIslands + editorIslands { v.fill = originalFills[ObjectIdentifier(v)]! }
        for v in toolIslands + editorIslands { v.cornerRadius = 0 }
        for v in chrome {
            let b = originalBorders[ObjectIdentifier(v)]!
            v.topBorder = b[0]; v.bottomBorder = b[1]; v.leftBorder = b[2]; v.rightBorder = b[3]
            v.needsDisplay = true
        }
        for (i, e) in edges.enumerated() { e.0.constant = originalConstants[i] }
        for s in splits { s.islandGap = nil }
    }
}
