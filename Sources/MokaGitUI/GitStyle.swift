import AppKit
import MokaCore
import MokaGit

// MARK: - Pure helpers (unit tested)

/// "3 hours ago" style dates for the Log tab.
enum RelativeDate {
    static func string(from date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 45 { return "just now" }
        func unit(_ n: Int, _ name: String) -> String { "\(n) \(name)\(n == 1 ? "" : "s") ago" }
        let minutes = (s + 30) / 60
        if minutes < 60 { return unit(max(1, minutes), "minute") }
        let hours = (s + 1800) / 3600
        if hours < 24 { return unit(hours, "hour") }
        let days = s / 86400
        if days == 1 { return "yesterday" }
        if days < 7 { return unit(days, "day") }
        if days < 30 { return unit(days / 7, "week") }
        if days < 365 { return unit(days / 30, "month") }
        return unit(days / 365, "year")
    }
}

/// One decoration pill ("main", "origin/main", "tag: v1", "HEAD -> main") shown in the Log.
struct RefLabel: Equatable {
    enum Kind { case head, local, remote, tag }
    var name: String
    var kind: Kind

    static func parse(_ refs: [String], remotes: Set<String> = ["origin", "upstream"]) -> [RefLabel] {
        refs.map { r in
            if r.hasPrefix("HEAD -> ") { return RefLabel(name: String(r.dropFirst(8)), kind: .head) }
            if r == "HEAD" { return RefLabel(name: "HEAD", kind: .head) }
            if r.hasPrefix("tag: ") { return RefLabel(name: String(r.dropFirst(5)), kind: .tag) }
            if let slash = r.firstIndex(of: "/"), remotes.contains(String(r[..<slash])) { return RefLabel(name: r, kind: .remote) }
            return RefLabel(name: r, kind: .local)
        }
    }

    /// The pill's ink from the theme: HEAD the accent, local branches meadow, remotes plum, tags marigold.
    func color(in t: ChromeTheme) -> NSColor {
        switch kind {
        case .head: return t.accent
        case .local: return t.meadow
        case .remote: return t.plum
        case .tag: return t.marigold
        }
    }
}

/// Icon + colour for a file in change lists.
enum FileIcon {
    enum Category { case php, js, css, data, markdown, other }
    static func category(for path: String) -> Category {
        switch (path as NSString).pathExtension.lowercased() {
        case "php", "phtml": return .php
        case "js", "jsx", "mjs", "cjs", "ts", "tsx": return .js
        case "css", "scss", "sass", "less": return .css
        case "json", "yaml", "yml", "toml", "xml": return .data
        case "md", "markdown", "txt": return .markdown
        default: return .other
        }
    }
    static func symbol(for c: Category) -> String {
        switch c {
        case .php: return "chevron.left.forwardslash.chevron.right"
        case .js: return "curlybraces"
        case .css: return "paintbrush"
        case .data: return "list.bullet.indent"
        case .markdown: return "doc.richtext"
        case .other: return "doc"
        }
    }
    /// The glyph's tint from the theme's code roles: PHP plum, scripts marigold, styles lagoon, the rest muted.
    static func color(for c: Category, in t: ChromeTheme) -> NSColor {
        switch c {
        case .php: return t.plum
        case .js: return t.marigold
        case .css: return t.lagoon
        case .data, .markdown, .other: return t.mutedText
        }
    }
    @MainActor static func image(for path: String, in view: NSView) -> NSImage? {
        let c = category(for: path)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            .applying(.init(paletteColors: [color(for: c, in: ChromeTheme.current(for: view))]))
        return NSImage(systemSymbolName: symbol(for: c), accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }
}

enum GitStyle {
    /// `git for-each-ref %(upstream:track,nobracket)` value: "ahead 1, behind 2", "ahead 3", "behind 1", "gone", "".
    static func parseTrack(_ s: String) -> (ahead: Int, behind: Int) {
        var a = 0, b = 0
        for part in s.split(separator: ",") {
            let w = part.split(separator: " ")
            guard w.count == 2, let n = Int(w[1]) else { continue }
            if w[0] == "ahead" { a = n } else if w[0] == "behind" { b = n }
        }
        return (a, b)
    }

    static func statusCode(_ k: ChangedFile.Kind) -> String {
        switch k {
        case .added, .copied: return "A"
        case .deleted: return "D"
        case .modified, .renamed, .typeChanged: return "M"
        case .other: return "M"
        }
    }

    static func isDark(_ v: NSView) -> Bool {
        v.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Name (status coloured, struck through when deleted) + directory in secondary text.
    @MainActor static func fileString(path: String, code: String, in view: NSView, showDir: Bool = true) -> NSAttributedString {
        let t = ChromeTheme.current(for: view)
        let name = (path as NSString).lastPathComponent, dir = (path as NSString).deletingLastPathComponent
        var attrs: [NSAttributedString.Key: Any] = [.font: UI.Font.ui(13),
                                                    .foregroundColor: UIStyle.statusColor(code, in: t)]
        if code == "D" { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        let s = NSMutableAttributedString(string: name, attributes: attrs)
        if showDir, !dir.isEmpty {
            s.append(NSAttributedString(string: "  " + dir, attributes: [.font: UI.Font.monoUI(11), .foregroundColor: t.mutedText]))
        }
        return s
    }
}

// MARK: - Shared views

/// Panel-coloured row holding toolbar items (left) and trailing items (right); a hairline below when `border`.
final class ToolbarRow: ThemedView {
    private let hairline: Bool
    init(left: [NSView], right: [NSView] = [], height: CGFloat = 36, border: Bool = false) {
        hairline = border
        super.init(frame: .zero)
        let l = NSStackView(views: left), r = NSStackView(views: right)
        for s in [l, r] { s.orientation = .horizontal; s.spacing = 2; s.alignment = .centerY; s.translatesAutoresizingMaskIntoConstraints = false; addSubview(s) }
        r.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            l.centerYAnchor.constraint(equalTo: centerYAnchor),
            r.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            r.centerYAnchor.constraint(equalTo: centerYAnchor),
            r.leadingAnchor.constraint(greaterThanOrEqualTo: l.trailingAnchor, constant: 8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard hairline else { return }
        ChromeTheme.current(for: self).hairline.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// Plain clickable text ("Details…") in the accent colour.
final class LinkButton: NSButton {
    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        isBordered = false
        self.title = title; self.target = target; self.action = action
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UI.Font.ui(13), .foregroundColor: ChromeTheme.current(for: self).accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue])
        super.draw(dirtyRect)
    }
}

/// 1x16 vertical hairline used between toolbar groups.
final class ToolbarSeparator: ThemedView {
    init() {
        super.init(frame: .zero)
        fill = { $0.hairline }
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 1).isActive = true
        heightAnchor.constraint(equalToConstant: 16).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// NSTextView that shows a placeholder while empty.
final class PlaceholderTextView: NSTextView {
    var placeholder = "" { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let x = textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 5)
        (placeholder as NSString).draw(at: NSPoint(x: x, y: textContainerOrigin.y), withAttributes: [
            .font: font ?? UI.Font.ui(UI.Font.base), .foregroundColor: ChromeTheme.current(for: self).secondaryText])
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
}

/// The commit message's raised document card: `document` fill, hairline rim, radius 12.
final class BorderedBox: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.large, yRadius: UI.Radius.large)
        t.document.setFill(); p.fill()
        t.hairline.setStroke(); p.lineWidth = 1; p.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// Label whose colour follows the New UI theme (primary / secondary / error text).
final class ThemedLabel: NSTextField {
    enum Role { case primary, secondary, error }
    var role: Role { didSet { applyColor() } }
    init(_ s: String = "", size: CGFloat = 12, weight: NSFont.Weight = .regular, role: Role = .secondary) {
        self.role = role
        super.init(frame: .zero)
        stringValue = s
        isEditable = false; isSelectable = false; isBordered = false; drawsBackground = false
        font = UI.Font.ui(size, weight)
        lineBreakMode = .byTruncatingTail
        applyColor()
    }
    required init?(coder: NSCoder) { fatalError() }
    func applyColor() {
        let t = ChromeTheme.current(for: self)
        switch role {
        case .primary: textColor = t.text
        case .secondary: textColor = t.secondaryText
        case .error: textColor = t.poppy
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyColor() }
}
