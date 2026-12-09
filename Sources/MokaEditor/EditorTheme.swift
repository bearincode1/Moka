import AppKit
import MokaSyntax
import MokaCore

public struct EditorTheme {
    public var isDark: Bool
    public var background: NSColor
    public var foreground: NSColor
    public var gutterBackground: NSColor
    public var gutterText: NSColor
    public var gutterCurrentText: NSColor
    public var currentLine: NSColor
    public var selection: NSColor
    public var colors: [TokenKind: NSColor]
    public var errorColor: NSColor
    public var warningColor: NSColor
    public var infoColor: NSColor
    public var addedColor: NSColor
    public var modifiedColor: NSColor
    public var deletedColor: NSColor

    public static func current(for appearance: NSAppearance) -> EditorTheme {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return EditorThemeCache.shared.theme(dark: dark)
    }

    private static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    /// PhpStorm New UI "Dark" editor scheme.
    public static let darcula: EditorTheme = {
        let fg = hex(0xBCBEC4)
        return EditorTheme(
            isDark: true, background: hex(0x1E1F22), foreground: fg,
            gutterBackground: hex(0x1E1F22), gutterText: hex(0x4B5059), gutterCurrentText: hex(0xA1A3AB),
            currentLine: hex(0x26282E), selection: hex(0x214283),
            colors: [
                .keyword: hex(0xCF8E6D), .type: fg, .function: hex(0x56A8F5), .variable: hex(0xC77DBB),
                .string: hex(0x6AAB73), .number: hex(0x2AACB8), .comment: hex(0x7A7E85), .operator: fg,
                .tag: hex(0xD5B778), .attribute: hex(0xBABABA), .punctuation: fg, .constant: hex(0xC77DBB),
                .annotation: hex(0xB3AE60), .escape: hex(0xCF8E6D), .heading: hex(0x56A8F5), .link: hex(0x548AF7),
                .plain: fg],
            errorColor: hex(0xF75464), warningColor: hex(0xF2C55C), infoColor: hex(0x548AF7),
            addedColor: hex(0x549159), modifiedColor: hex(0x375FAD), deletedColor: hex(0x868A91))
    }()

    /// PhpStorm New UI "Light" editor scheme.
    public static let light: EditorTheme = {
        let fg = hex(0x080808)
        return EditorTheme(
            isDark: false, background: hex(0xFFFFFF), foreground: fg,
            gutterBackground: hex(0xFFFFFF), gutterText: hex(0xAEB3C2), gutterCurrentText: hex(0x767A8A),
            currentLine: hex(0xF5F8FE), selection: hex(0xA6D2FF),
            colors: [
                .keyword: hex(0x0033B3), .type: fg, .function: hex(0x00627A), .variable: hex(0x871094),
                .string: hex(0x067D17), .number: hex(0x1750EB), .comment: hex(0x8C8C8C), .operator: fg,
                .tag: hex(0x0033B3), .attribute: hex(0x174AD4), .punctuation: fg, .constant: hex(0x871094),
                .annotation: hex(0x9E880D), .escape: hex(0x0037A6), .heading: hex(0x0033B3), .link: hex(0x2A5DB0),
                .plain: fg],
            errorColor: hex(0xE55765), warningColor: hex(0xC29E4A), infoColor: hex(0x3574F0),
            addedColor: hex(0xC9DEC1), modifiedColor: hex(0xC3D6E8), deletedColor: hex(0xC8CCD5))
    }()
}

// MARK: - Resolution from `Theme`

extension TokenKind: CaseIterable {
    public static let allCases: [TokenKind] = [.keyword, .type, .function, .variable, .string, .number, .comment, .operator,
                                               .tag, .attribute, .punctuation, .constant, .annotation, .escape, .heading, .link, .plain]

    /// Stable key used in `Theme.tokens`.
    public var themeKey: String {
        switch self {
        case .keyword: return "keyword"
        case .type: return "type"
        case .function: return "function"
        case .variable: return "variable"
        case .string: return "string"
        case .number: return "number"
        case .comment: return "comment"
        case .operator: return "operator"
        case .tag: return "tag"
        case .attribute: return "attribute"
        case .punctuation: return "punctuation"
        case .constant: return "constant"
        case .annotation: return "annotation"
        case .escape: return "escape"
        case .heading: return "heading"
        case .link: return "link"
        case .plain: return "plain"
        }
    }
}

extension Theme {
    /// The editor colours of this theme (not cached; use `EditorTheme.current(for:)` for the cached active one).
    /// Missing or unparsable keys fall back to the matching built-in editor scheme.
    public var editorTheme: EditorTheme {
        var t = isDark ? EditorTheme.darcula : EditorTheme.light
        func c(_ key: String, _ fb: NSColor) -> NSColor { editor[key].flatMap(ThemeColor.parse) ?? fb }
        t.isDark = isDark
        t.background = c("background", t.background)
        t.foreground = c("foreground", t.foreground)
        t.gutterBackground = c("gutterBackground", t.gutterBackground)
        t.gutterText = c("gutterText", t.gutterText)
        t.gutterCurrentText = c("gutterCurrentText", t.gutterCurrentText)
        t.currentLine = c("currentLine", t.currentLine)
        t.selection = c("selection", t.selection)
        t.errorColor = c("errorColor", t.errorColor)
        t.warningColor = c("warningColor", t.warningColor)
        t.infoColor = c("infoColor", t.infoColor)
        t.addedColor = c("addedColor", t.addedColor)
        t.modifiedColor = c("modifiedColor", t.modifiedColor)
        t.deletedColor = c("deletedColor", t.deletedColor)
        for kind in TokenKind.allCases {
            t.colors[kind] = tokens[kind.themeKey].flatMap(ThemeColor.parse) ?? t.colors[kind]
        }
        return t
    }
}

/// Caches the `EditorTheme` built from the active theme per appearance; dropped when the registry's generation changes.
final class EditorThemeCache: @unchecked Sendable {
    static let shared = EditorThemeCache()
    private let lock = NSLock()
    private var generation = -1
    private var cache: [String: EditorTheme] = [:]

    func theme(dark: Bool) -> EditorTheme {
        let registry = ThemeRegistry.shared
        let gen = registry.generation
        let resolved = registry.resolvedTheme(dark: dark)
        return lock.withLock {
            if generation != gen { cache = [:]; generation = gen }
            if let t = cache[resolved.id] { return t }
            let t = resolved.editorTheme
            cache[resolved.id] = t
            return t
        }
    }
}
