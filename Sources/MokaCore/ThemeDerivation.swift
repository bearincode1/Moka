import AppKit

/// WCAG 2.x contrast helpers.
public enum Contrast {
    /// Relative luminance (0...1) of an sRGB colour.
    public static func luminance(_ c: NSColor) -> Double {
        let s = c.usingColorSpace(.sRGB) ?? c
        func lin(_ v: CGFloat) -> Double {
            let x = Double(v)
            return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(s.redComponent) + 0.7152 * lin(s.greenComponent) + 0.0722 * lin(s.blueComponent)
    }

    /// Contrast ratio (1...21) between two colours.
    public static func ratio(_ a: NSColor, _ b: NSColor) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

/// Fills every missing or unparsable colour of a theme so that resolution never leaves a gap, and enforces the islands backdrop floor.
public enum ThemeDerivation {
    /// JetBrains' recommended minimum between the window backdrop and the surfaces drawn over it.
    public static let backdropFloor = 1.20

    static let chromeKeys = ["panel", "editor", "border", "hover", "selected", "treeSelection", "accent", "text", "secondaryText"]
    static let tokenKeys = ["keyword", "type", "function", "variable", "string", "number", "comment", "operator", "tag", "attribute",
                            "punctuation", "constant", "annotation", "escape", "heading", "link", "plain"]
    static let editorKeys = ["background", "foreground", "gutterBackground", "gutterText", "gutterCurrentText", "currentLine",
                             "selection", "errorColor", "warningColor", "infoColor", "addedColor", "modifiedColor", "deletedColor"]

    public static func complete(_ t: Theme) -> Theme {
        let base = t.isDark ? BuiltInThemes.phpstormDark : BuiltInThemes.phpstormLight
        var out = t
        func get(_ d: [String: String], _ k: String) -> NSColor? { d[k].flatMap(ThemeColor.parse) }
        func baseColor(_ d: [String: String], _ k: String) -> NSColor { get(d, k) ?? .gray }

        // Editor
        var e: [String: String] = [:]
        for (k, v) in t.editor where ThemeColor.parse(v) != nil { e[k] = v }
        let bg = get(e, "background") ?? baseColor(base.editor, "background")
        let fg = get(e, "foreground") ?? baseColor(base.editor, "foreground")
        e["background"] = ThemeColor.hex(bg); e["foreground"] = ThemeColor.hex(fg)

        var tk0: [String: String] = [:]
        for (k, v) in t.tokens where ThemeColor.parse(v) != nil { tk0[k] = v }

        // Chrome
        var c: [String: String] = [:]
        for (k, v) in t.chrome where ThemeColor.parse(v) != nil { c[k] = v }
        let dir: CGFloat = t.isDark ? 1 : -1      // dark themes lift surfaces, light themes sink them
        let editorSurface = get(c, "editor") ?? bg
        c["editor"] = ThemeColor.hex(editorSurface)
        let panel = get(c, "panel") ?? shift(bg, dir * 0.04)
        c["panel"] = ThemeColor.hex(panel)
        let text = get(c, "text") ?? fg
        c["text"] = ThemeColor.hex(text)
        let accent = get(c, "accent") ?? get(e, "infoColor") ?? get(tk0, "function") ?? get(tk0, "keyword")
            ?? baseColor(base.chrome, "accent")
        c["accent"] = ThemeColor.hex(accent)
        if c["border"] == nil { c["border"] = ThemeColor.hex(blend(text, over: panel, 0.12)) }
        if c["hover"] == nil { c["hover"] = ThemeColor.hex(shift(panel, dir * 0.06)) }
        if c["selected"] == nil { c["selected"] = ThemeColor.hex(shift(panel, dir * 0.10)) }
        if c["treeSelection"] == nil { c["treeSelection"] = ThemeColor.hex(blend(accent, over: panel, 0.35)) }
        if c["secondaryText"] == nil { c["secondaryText"] = ThemeColor.hex(blend(text, over: panel, 0.60)) }

        // Editor, remaining keys
        if e["gutterBackground"] == nil { e["gutterBackground"] = ThemeColor.hex(bg) }
        let gutterBG = get(e, "gutterBackground") ?? bg
        if e["gutterText"] == nil { e["gutterText"] = ThemeColor.hex(blend(fg, over: gutterBG, 0.40)) }
        if e["gutterCurrentText"] == nil { e["gutterCurrentText"] = ThemeColor.hex(blend(fg, over: gutterBG, 0.70)) }
        if e["currentLine"] == nil { e["currentLine"] = ThemeColor.hex(shift(bg, dir * 0.04)) }
        if e["selection"] == nil { e["selection"] = ThemeColor.hex(blend(accent, over: bg, 0.35)) }
        for k in editorKeys where e[k] == nil { e[k] = base.editor[k] }

        // Tokens
        var tk: [String: String] = [:]
        for (k, v) in t.tokens where ThemeColor.parse(v) != nil { tk[k] = v }
        for k in tokenKeys where tk[k] == nil { tk[k] = ThemeColor.hex(fg) }

        out.chrome = c; out.editor = e; out.tokens = tk

        // Backdrop
        var style = t.style
        let surfaces = [panel, editorSurface]
        func ok(_ w: NSColor) -> Bool { surfaces.allSatisfy { Contrast.ratio(w, $0) >= backdropFloor } }
        var w = style.windowBackground.flatMap(ThemeColor.parse)
        if w == nil || !ok(w!) { w = backdrop(from: w, surfaces: surfaces, dark: t.isDark) }
        style.windowBackground = ThemeColor.hex(w!)
        out.style = style
        return out
    }

    /// A colour at least 1.20:1 away from every surface, starting from `seed` (or the darkest/lightest surface) and
    /// moving toward black for dark themes and toward white for light themes, then the other way if that cannot work.
    private static func backdrop(from seed: NSColor?, surfaces: [NSColor], dark: Bool) -> NSColor {
        func ok(_ w: NSColor) -> Bool { surfaces.allSatisfy { Contrast.ratio(w, $0) >= backdropFloor } }
        let start = seed ?? surfaces.min { Contrast.luminance($0) < Contrast.luminance($1) }!
        for dir in (dark ? [-1.0, 1.0] : [1.0, -1.0]) {
            var cand = start
            for _ in 0..<100 {
                cand = shift(cand, CGFloat(dir) * 0.01)
                if ok(cand) { return cand }
            }
        }
        return dark ? .black : .white
    }

    // MARK: Colour maths (sRGB, opaque result)

    /// Moves HSL lightness by `delta` (-1...1), clamped.
    static func shift(_ c: NSColor, _ delta: CGFloat) -> NSColor {
        var (h, s, l) = hsl(c)
        l = max(0, min(1, l + delta))
        if l == 0 || l == 1 { s = 0 }
        return fromHSL(h, s, l)
    }

    /// `top` at `amount` opacity over `bottom`.
    static func blend(_ top: NSColor, over bottom: NSColor, _ amount: CGFloat) -> NSColor {
        let t = top.usingColorSpace(.sRGB) ?? top, b = bottom.usingColorSpace(.sRGB) ?? bottom
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { y + (x - y) * amount }
        return NSColor(srgbRed: m(t.redComponent, b.redComponent), green: m(t.greenComponent, b.greenComponent),
                       blue: m(t.blueComponent, b.blueComponent), alpha: 1)
    }

    private static func hsl(_ c: NSColor) -> (CGFloat, CGFloat, CGFloat) {
        let s = c.usingColorSpace(.sRGB) ?? c
        let r = s.redComponent, g = s.greenComponent, b = s.blueComponent
        let mx = max(r, g, b), mn = min(r, g, b), l = (mx + mn) / 2
        guard mx != mn else { return (0, 0, l) }
        let d = mx - mn
        let sat = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: CGFloat
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h /= 6
        return (h, sat, l)
    }

    private static func fromHSL(_ h: CGFloat, _ s: CGFloat, _ l: CGFloat) -> NSColor {
        guard s > 0 else { return NSColor(srgbRed: l, green: l, blue: l, alpha: 1) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func f(_ t0: CGFloat) -> CGFloat {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        return NSColor(srgbRed: f(h + 1.0 / 3), green: f(h), blue: f(h - 1.0 / 3), alpha: 1)
    }
}
