import AppKit
import IDEmCore
import IDEmEditor
import IDEmGitUI

/// Colours and spacing scale shared by the transcript and the session file lists. All colours are dynamic, so they
/// follow the active IDE theme and light/dark appearance without views having to refresh.
enum TX {
    // Vertical spacing scale.
    static let s1: CGFloat = 2, s2: CGFloat = 4, s3: CGFloat = 8, s4: CGFloat = 14, s5: CGFloat = 20
    /// Reading column: the transcript, the turn cards and the composer share this maximum width.
    static let column: CGFloat = 800
    static let gutter: CGFloat = 18
    /// Gap between transcript blocks.
    static let gap: CGFloat = 20

    private static func chrome(_ f: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in
            f(ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
    }
    static let text = chrome { $0.text }
    static let secondary = chrome { $0.secondaryText }
    static let dim = chrome { $0.secondaryText.withAlphaComponent(0.75) }
    static let accent = chrome { $0.accent }
    static let hover = chrome { $0.hover }
    static let border = chrome { $0.selected }
    static let quoteBar = chrome { $0.secondaryText.withAlphaComponent(0.5) }
    static let panel = chrome { $0.panel }
    /// Inline `code` pill and fenced block panel.
    /// Under a Roast theme `selected` is a ~7 % wash, so forcing 75 % alpha onto it would make a cream pill under light
    /// text; the Roast chip is the faint `fill` instead.
    static let codePill = NSColor(name: nil) { ap in
        let dark = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
        if RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil { return t.fill }
        return t.isDark ? t.selected.withAlphaComponent(0.75) : t.hover.blended(withFraction: 0.35, of: t.selected) ?? t.hover
    }
    static let codeBlock = chrome { $0.isDark ? $0.panel : $0.panel }

    static let added = FileChangeStyle.color(.added)
    static let modified = FileChangeStyle.color(.modified)
    static let deleted = FileChangeStyle.color(.deleted)
}

/// What a transcript line looks like under the current theme. Under a Roast theme: mono 12 tool lines with a coloured
/// bullet, `└` result lines in secondary text, `ui(14)` prose. Under any other theme every value is what the
/// transcript used before the Roast themes existed.
@MainActor struct TranscriptStyle {
    let chrome: ChromeTheme
    let roast: RoastStyle?

    /// The kinds of line the transcript draws. Tool kinds map as: read and search → `.read`; edit, delete and move →
    /// `.edit`; execute → `.bash`; fetch, switch_mode and other → `.toolUse`; think → `.thinking`; any failed call →
    /// `.error`. `.thinking`, `.system` and `.result` take a secondary-text bullet under a Roast.
    enum LineKind: Equatable { case toolUse, read, edit, bash, error, thinking, system, result, prose }

    static func lineKind(_ kind: ToolKind, _ status: ToolStatus) -> LineKind {
        if status == .failed { return .error }
        switch kind {
        case .read, .search: return .read
        case .edit, .delete, .move: return .edit
        case .execute: return .bash
        case .think: return .thinking
        case .fetch, .switch_mode, .other: return .toolUse
        }
    }

    /// The style in effect for `view`'s appearance (the application's when nil).
    static func resolve(for view: NSView?) -> TranscriptStyle {
        let app = view?.effectiveAppearance ?? NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        let dark = app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return TranscriptStyle(chrome: ThemeRegistry.shared.resolvedChrome(dark: dark),
                               roast: RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)))
    }

    /// Changes whenever a rendered transcript has to be rebuilt: roast or not, and which appearance of the roast.
    var renderKey: String { roast == nil ? "plain" : (chrome.isDark ? "roast-dark" : "roast-light") }

    /// Font and colour of the line's text.
    func attributes(for line: LineKind) -> [NSAttributedString.Key: Any] {
        if roast != nil {
            switch line {
            case .toolUse, .read, .edit, .bash, .error: return [.font: UI.Font.monoUI(12), .foregroundColor: chrome.text]
            case .thinking, .system: return [.font: UI.Font.monoUI(12), .foregroundColor: chrome.secondaryText]
            case .result: return [.font: UI.Font.monoUI(11), .foregroundColor: chrome.secondaryText]
            case .prose: return [.font: UI.Font.ui(14), .foregroundColor: chrome.text]
            }
        }
        switch line {
        case .toolUse, .read, .edit, .bash: return [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: TX.secondary]
        case .error: return [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: TX.deleted]
        case .thinking, .system: return [.font: NSFont.systemFont(ofSize: UI.Font.body).italic(), .foregroundColor: TX.dim]
        case .result: return [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: TX.dim]
        case .prose: return [.font: NSFont.systemFont(ofSize: UI.Font.base), .foregroundColor: TX.text]
        }
    }

    /// The `●` colour of a line; `pending` calls are quieter.
    func bulletColor(for line: LineKind, pending: Bool = false) -> NSColor {
        if roast != nil {
            let c: NSColor
            switch line {
            case .toolUse: c = chrome.enamel(.tangerine)
            case .read: c = chrome.enamel(.lagoon)
            case .edit: c = chrome.enamel(.plum)
            case .bash: c = chrome.enamel(.meadow)
            case .error: c = chrome.enamel(.poppy)
            case .thinking, .system, .result, .prose: c = chrome.secondaryText
            }
            return pending ? c.withAlphaComponent(0.5) : c
        }
        switch line {
        case .error: return TX.deleted
        case .thinking, .system: return TX.dim
        default: return pending ? TX.dim : TX.secondary
        }
    }

    var bulletFont: NSFont { roast != nil ? UI.Font.monoUI(10) : NSFont.systemFont(ofSize: 8) }
    /// `⎿` today, `└` under a Roast.
    var resultMarker: String { roast != nil ? "└" : "⎿" }
    /// Added and deleted line colours of a diff.
    var diffColours: (added: NSColor, deleted: NSColor) {
        roast != nil ? (chrome.enamel(.meadow), chrome.enamel(.poppy)) : (TX.added, TX.deleted)
    }
    /// Mono font of tool output and diffs under a Roast; nil keeps the caller's (the editor font).
    var bodyFont: NSFont? { roast != nil ? UI.Font.monoUI(11.5) : nil }
}

extension NSFont {
    func italic() -> NSFont { NSFontManager.shared.convert(self, toHaveTrait: .italicFontMask) }
}

/// Change-type colouring for file names (agent file list, review list).
enum FileChangeStyle {
    private static func luminance(_ c: NSColor) -> CGFloat {
        let s = c.usingColorSpace(.sRGB) ?? c
        return 0.2126 * s.redComponent + 0.7152 * s.greenComponent + 0.0722 * s.blueComponent
    }

    /// The editor theme's colour for the kind, nudged until it reads as text on the editor background.
    static func color(_ kind: ChangedFile.Kind) -> NSColor {
        NSColor(name: nil) { ap in
            let theme = EditorTheme.current(for: ap)
            let chrome = ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            var base: NSColor
            switch kind {
            case .added, .copied: base = theme.addedColor
            case .deleted: base = theme.deletedColor
            case .modified, .typeChanged, .renamed, .other: base = theme.modifiedColor
            }
            let rgb = base.usingColorSpace(.sRGB) ?? base
            // Grey "deleted" markers carry no hue; use a red so removals stand out.
            if kind == .deleted, max(rgb.redComponent, rgb.greenComponent, rgb.blueComponent) - min(rgb.redComponent, rgb.greenComponent, rgb.blueComponent) < 0.15 {
                base = chrome.isDark ? ChromeTheme.hex(0xE06C75) : ChromeTheme.hex(0xC0392B)
            }
            if kind == .renamed { base = chrome.accent }
            let bg = theme.background
            var c = base
            var n = 0
            while abs(luminance(c) - luminance(bg)) < 0.38, n < 8 {
                c = c.blended(withFraction: 0.2, of: chrome.text) ?? c
                n += 1
            }
            return c
        }
    }

    static func attributed(path: String, oldPath: String?, kind: ChangedFile.Kind, font: NSFont) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color(kind)]
        if kind == .deleted { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if kind == .renamed, let old = oldPath, old != path {
            let out = NSMutableAttributedString(string: old, attributes: [.font: font, .foregroundColor: TX.secondary,
                                                                          .strikethroughStyle: NSUnderlineStyle.single.rawValue])
            out.append(NSAttributedString(string: " → ", attributes: [.font: font, .foregroundColor: TX.secondary]))
            out.append(NSAttributedString(string: path, attributes: attrs))
            return out
        }
        return NSAttributedString(string: path, attributes: attrs)
    }

    static var glyph: (ChangedFile.Kind) -> String = {
        switch $0 { case .added, .copied: return "A"; case .deleted: return "D"; case .renamed: return "R"; default: return "M" }
    }
}
