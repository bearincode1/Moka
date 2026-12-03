import AppKit

/// Shape/material options of a theme (islands, corner radius, vibrancy…).
public struct ThemeStyle: Codable, Hashable, Sendable {
    public var islands: Bool = false
    public var cornerRadius: Double = 10
    public var gap: Double = 6
    public var windowBackground: String? = nil
    public var distinctToolWindowBackground: Bool = true
    public var material: String = "none"
    public var chromeOpacity: Double = 1.0
    public var editorOpacity: Double = 1.0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ThemeStyle()
        islands = (try? c.decode(Bool.self, forKey: .islands)) ?? d.islands
        cornerRadius = (try? c.decode(Double.self, forKey: .cornerRadius)) ?? d.cornerRadius
        gap = (try? c.decode(Double.self, forKey: .gap)) ?? d.gap
        windowBackground = try? c.decode(String.self, forKey: .windowBackground)
        distinctToolWindowBackground = (try? c.decode(Bool.self, forKey: .distinctToolWindowBackground)) ?? d.distinctToolWindowBackground
        material = (try? c.decode(String.self, forKey: .material)) ?? d.material
        chromeOpacity = (try? c.decode(Double.self, forKey: .chromeOpacity)) ?? d.chromeOpacity
        editorOpacity = (try? c.decode(Double.self, forKey: .editorOpacity)) ?? d.editorOpacity
    }
}

/// A named set of colours for the chrome, the editor and syntax tokens (one theme serves one appearance).
/// `chrome` keys are `ChromeTheme` property names, `editor` keys are `EditorTheme` colour property names,
/// `tokens` keys are `TokenKind` names. Decoding is tolerant; missing keys are completed by the registry.
public struct Theme: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var isDark: Bool
    public var chrome: [String: String]
    public var editor: [String: String]
    public var tokens: [String: String]
    public var style: ThemeStyle
    public var source: String?

    public init(id: String, name: String, isDark: Bool, chrome: [String: String] = [:], editor: [String: String] = [:],
                tokens: [String: String] = [:], style: ThemeStyle = ThemeStyle(), source: String? = nil) {
        self.id = id; self.name = name; self.isDark = isDark
        self.chrome = chrome; self.editor = editor; self.tokens = tokens
        self.style = style; self.source = source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        isDark = (try? c.decode(Bool.self, forKey: .isDark)) ?? false
        chrome = (try? c.decode([String: String].self, forKey: .chrome)) ?? [:]
        editor = (try? c.decode([String: String].self, forKey: .editor)) ?? [:]
        tokens = (try? c.decode([String: String].self, forKey: .tokens)) ?? [:]
        style = (try? c.decode(ThemeStyle.self, forKey: .style)) ?? ThemeStyle()
        source = try? c.decode(String.self, forKey: .source)
    }

    /// This theme with every missing or unparsable key filled from `base` (Task 2 replaces this with derivation).
    func completed(over base: Theme) -> Theme {
        func merge(_ mine: [String: String], _ theirs: [String: String]) -> [String: String] {
            var out = theirs
            for (k, v) in mine where ThemeColor.parse(v) != nil { out[k] = v }
            return out
        }
        var t = self
        t.chrome = merge(chrome, base.chrome)
        t.editor = merge(editor, base.editor)
        t.tokens = merge(tokens, base.tokens)
        return t
    }

    public var chromeTheme: ChromeTheme { ChromeTheme(theme: self) }
}

/// Parsing and formatting of `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA` colours (sRGB).
public enum ThemeColor {
    public static func parse(_ s: String) -> NSColor? {
        var h = s.trimmingCharacters(in: .whitespaces)
        guard h.hasPrefix("#") else { return nil }
        h.removeFirst()
        guard [3, 4, 6, 8].contains(h.count), h.allSatisfy({ $0.isHexDigit }) else { return nil }
        if h.count <= 4 { h = h.map { "\($0)\($0)" }.joined() }
        guard let v = UInt64(h, radix: 16) else { return nil }
        let hasAlpha = h.count == 8
        let r = CGFloat((v >> (hasAlpha ? 24 : 16)) & 255) / 255
        let g = CGFloat((v >> (hasAlpha ? 16 : 8)) & 255) / 255
        let b = CGFloat((v >> (hasAlpha ? 8 : 0)) & 255) / 255
        let a = hasAlpha ? CGFloat(v & 255) / 255 : 1
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// `#RRGGBB`, or `#RRGGBBAA` when not opaque.
    public static func hex(_ c: NSColor) -> String {
        let s = c.usingColorSpace(.sRGB) ?? c
        func b(_ x: CGFloat) -> Int { max(0, min(255, Int((x * 255).rounded()))) }
        let base = String(format: "#%02X%02X%02X", b(s.redComponent), b(s.greenComponent), b(s.blueComponent))
        let a = b(s.alphaComponent)
        return a == 255 ? base : base + String(format: "%02X", a)
    }
}
