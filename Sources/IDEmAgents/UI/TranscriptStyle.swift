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
    static let codePill = chrome { $0.isDark ? $0.selected.withAlphaComponent(0.75) : $0.hover.blended(withFraction: 0.35, of: $0.selected) ?? $0.hover }
    static let codeBlock = chrome { $0.isDark ? $0.panel : $0.panel }

    static let added = FileChangeStyle.color(.added)
    static let modified = FileChangeStyle.color(.modified)
    static let deleted = FileChangeStyle.color(.deleted)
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
