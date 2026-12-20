import AppKit
import MokaCore
import MokaEditor
import MokaGitUI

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
    static let quoteBar = chrome { $0.accent }
    static let panel = chrome { $0.panel }
    /// Inline `code` pill and fenced block panel: the faint control fill.
    static let codePill = chrome { $0.fill }
    static let codeBlock = chrome { $0.fill }

    static let added = FileChangeStyle.color(.added)
    static let modified = FileChangeStyle.color(.modified)
    static let deleted = FileChangeStyle.color(.deleted)
}

/// What a transcript line looks like (Folio II, every theme): activity lines in the interface face with a status
/// icon, `└` results in mono, prose at 15 pt, the user's prompt as a Inter semibold quote.
@MainActor struct TranscriptStyle {
    let chrome: ChromeTheme

    /// The kinds of line the transcript draws. Tool kinds map as: read and search → `.read`; edit, delete and move →
    /// `.edit`; execute → `.bash`; fetch, switch_mode and other → `.toolUse`; think → `.thinking`; any failed call →
    /// `.error`.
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
        return TranscriptStyle(chrome: ThemeRegistry.shared.resolvedChrome(dark: dark))
    }

    /// Changes whenever a rendered transcript has to be rebuilt: the theme's colours or type changed.
    var renderKey: String { "\(chrome.isDark ? "dark" : "light")|\(chrome.text)|\(chrome.accent)|\(UI.Font.ui(13).fontName)" }

    /// The user's prompt: Inter semibold 17 beside a 3-pt accent bar.
    var quoteFont: NSFont { UI.Font.heading(17) }
    static let quoteBarWidth: CGFloat = 3
    /// The agent's name at the head of its turn.
    var agentNameFont: NSFont { UI.Font.heading(19) }

    /// Font and colour of the line's text.
    func attributes(for line: LineKind) -> [NSAttributedString.Key: Any] {
        switch line {
        case .toolUse, .read, .edit, .bash: return [.font: UI.Font.ui(13), .foregroundColor: chrome.secondaryText]
        case .error: return [.font: UI.Font.ui(13), .foregroundColor: chrome.poppy]
        case .thinking, .system: return [.font: UI.Font.ui(13), .foregroundColor: chrome.secondaryText]
        case .result: return [.font: UI.Font.monoUI(12), .foregroundColor: chrome.mutedText]
        case .prose: return [.font: UI.Font.ui(15), .foregroundColor: chrome.text]
        }
    }

    /// The status icon's colour of a line: a finished command (tests, builds) in meadow, failures in poppy, the
    /// rest quiet; `pending` calls are dimmer.
    func bulletColor(for line: LineKind, pending: Bool = false) -> NSColor {
        let c: NSColor
        switch line {
        case .bash: c = chrome.meadow
        case .error: c = chrome.poppy
        default: c = chrome.secondaryText
        }
        return pending ? chrome.mutedText : c
    }

    /// `└` before a tool's result line.
    var resultMarker: String { "└" }
    /// Added and deleted line colours of a diff.
    var diffColours: (added: NSColor, deleted: NSColor) { (chrome.meadow, chrome.poppy) }
    /// Mono font of tool output and diffs.
    var bodyFont: NSFont { UI.Font.monoUI(12) }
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
