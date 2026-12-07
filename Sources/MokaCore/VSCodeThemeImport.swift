import AppKit

/// What an import produced, plus a report of everything that was not a straight copy.
public struct ImportResult {
    public var theme: Theme
    /// Token kinds that got their colour from a `tokenColors` scope.
    public var mappedTokens: Int
    /// Token kinds that fell back to the foreground colour.
    public var derivedTokens: Int
    /// Human-readable notes: unsupported colours, flattened alpha, contrast nudges, `include`…
    public var adjustments: [String]

    public var summary: String {
        "Imported \(theme.name) — \(mappedTokens) of \(mappedTokens + derivedTokens) token colours mapped, \(derivedTokens) derived"
    }
}

public enum VSCodeImportError: Error, LocalizedError {
    case tooLarge, notUTF8, tooDeep, notAnObject, invalidJSON

    public var errorDescription: String? {
        switch self {
        case .tooLarge: return "The theme file is too large (limit is 4 MiB)."
        case .notUTF8: return "The theme file is not valid UTF-8 text."
        case .tooDeep: return "The theme file is nested too deeply."
        case .notAnObject: return "The theme file does not contain a JSON object."
        case .invalidJSON: return "The theme file is not valid JSON."
        }
    }
}

/// Converts a VS Code colour theme (JSONC) into an IDEm `Theme`. `include` is not followed.
public enum VSCodeThemeImport {
    public static let maxBytes = 4 * 1024 * 1024
    static let maxDepth = 64

    // MARK: JSONC

    /// Removes `//` and `/* */` comments and trailing commas, leaving string contents untouched.
    public static func stripJSONC(_ s: String) -> String {
        let chars = Array(s)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0, inString = false
        // Pass 1: comments.
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
            } else if c == "\"" {
                inString = true; out.append(c); i += 1
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n", chars[i] != "\r\n", chars[i] != "\r" { i += 1 }
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i < chars.count, !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") { i += 1 }
                i = min(i + 2, chars.count)
                out.append(" ")
            } else {
                out.append(c); i += 1
            }
        }
        // Pass 2: trailing commas.
        var res: [Character] = []
        res.reserveCapacity(out.count)
        var lastComma: Int? = nil
        inString = false
        i = 0
        while i < out.count {
            let c = out[i]
            if inString {
                res.append(c)
                if c == "\\", i + 1 < out.count { res.append(out[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true; lastComma = nil; res.append(c)
            } else if c == "," {
                lastComma = res.count; res.append(c)
            } else if c == "}" || c == "]" {
                if let lc = lastComma { res[lc] = " " }
                lastComma = nil; res.append(c)
            } else {
                if !c.isWhitespace { lastComma = nil }
                res.append(c)
            }
            i += 1
        }
        return String(res)
    }

    /// Maximum bracket nesting outside strings (cheap guard before handing text to JSONSerialization).
    private static func nesting(_ s: String) -> Int {
        var depth = 0, maxD = 0, inString = false, escaped = false
        for u in s.utf8 {
            if inString {
                if escaped { escaped = false } else if u == 0x5C { escaped = true } else if u == 0x22 { inString = false }
            } else if u == 0x22 { inString = true }
            else if u == 0x7B || u == 0x5B { depth += 1; maxD = max(maxD, depth); if maxD > maxDepth { return maxD } }
            else if u == 0x7D || u == 0x5D { depth -= 1 }
        }
        return maxD
    }

    // MARK: Mapping tables (spec §4)

    private static let chromeSources: [(String, [String])] = [
        ("panel", ["sideBar.background", "activityBar.background"]),
        ("editor", ["editor.background"]),
        ("border", ["panel.border", "contrastBorder"]),
        ("hover", ["list.hoverBackground"]),
        ("selected", ["list.activeSelectionBackground", "list.inactiveSelectionBackground"]),
        ("treeSelection", ["list.activeSelectionBackground"]),
        ("accent", ["focusBorder", "button.background", "textLink.foreground"]),
        ("text", ["foreground", "editor.foreground"]),
        ("secondaryText", ["descriptionForeground"]),
    ]
    private static let editorSources: [(String, String)] = [
        ("background", "editor.background"), ("foreground", "editor.foreground"),
        ("gutterBackground", "editorGutter.background"), ("gutterText", "editorLineNumber.foreground"),
        ("gutterCurrentText", "editorLineNumber.activeForeground"), ("currentLine", "editor.lineHighlightBackground"),
        ("selection", "editor.selectionBackground"), ("errorColor", "editorError.foreground"),
        ("warningColor", "editorWarning.foreground"), ("infoColor", "editorInfo.foreground"),
        ("addedColor", "editorGutter.addedBackground"), ("modifiedColor", "editorGutter.modifiedBackground"),
        ("deletedColor", "editorGutter.deletedBackground"),
    ]
    /// Editor keys whose alpha IDEm renders (translucent overlays); everything else is flattened.
    private static let alphaEditorKeys: Set<String> = ["selection", "currentLine"]

    private static let tokenScopes: [(String, [String])] = [
        ("keyword", ["keyword", "storage"]),
        ("type", ["entity.name.type", "support.type"]),
        ("function", ["entity.name.function", "support.function"]),
        ("variable", ["variable"]),
        ("string", ["string"]),
        ("number", ["constant.numeric"]),
        ("comment", ["comment"]),
        ("operator", ["keyword.operator"]),
        ("tag", ["entity.name.tag"]),
        ("attribute", ["entity.other.attribute-name"]),
        ("punctuation", ["punctuation"]),
        ("constant", ["constant.language", "variable.other.constant"]),
        ("annotation", ["entity.name.decorator", "meta.annotation"]),
        ("escape", ["constant.character.escape"]),
        ("heading", ["markup.heading"]),
        ("link", ["markup.underline.link"]),
    ]

    // MARK: Parse

    public static func parse(data: Data, fileName: String) throws -> ImportResult {
        guard data.count <= maxBytes else { throw VSCodeImportError.tooLarge }
        guard var text = String(data: data, encoding: .utf8) else { throw VSCodeImportError.notUTF8 }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let stripped = stripJSONC(text)
        guard nesting(stripped) <= maxDepth else { throw VSCodeImportError.tooDeep }
        let any: Any
        do { any = try JSONSerialization.jsonObject(with: Data(stripped.utf8)) } catch { throw VSCodeImportError.invalidJSON }
        guard let root = any as? [String: Any] else { throw VSCodeImportError.notAnObject }

        var notes: [String] = []
        var unsupported: [String] = [], flattened: [String] = [], tokenAlpha: [String] = []
        if root["include"] != nil { notes.append("\"include\" is not followed; the colours it would supply were derived instead.") }

        let colors = root["colors"] as? [String: Any] ?? [:]
        func rawColor(_ key: String) -> NSColor? {
            guard let s = colors[key] as? String else { return nil }
            if let c = ThemeColor.parse(s) { return c }
            let msg = "Unsupported colour '\(s)' for \(key); derived instead."
            if !unsupported.contains(msg) { unsupported.append(msg) }
            return nil
        }

        let fileStem = (fileName as NSString).deletingPathExtension
        let rawName = (root["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? (fileStem.isEmpty ? "Imported theme" : fileStem) : rawName

        let bgRaw = rawColor("editor.background")
        let isDark: Bool
        switch (root["type"] as? String)?.lowercased() {
        case "dark", "hc", "hc-black": isDark = true
        case "light", "hc-light": isDark = false
        default: isDark = bgRaw.map { Contrast.luminance($0) < 0.5 } ?? true
        }
        let flatBase = bgRaw.map { NSColor(srgbRed: $0.srgbR, green: $0.srgbG, blue: $0.srgbB, alpha: 1) } ?? (isDark ? .black : .white)

        func flatten(_ c: NSColor, _ label: String) -> NSColor {
            let s = c.usingColorSpace(.sRGB) ?? c
            guard s.alphaComponent < 0.999 else { return s }
            if !flattened.contains(label) { flattened.append(label) }
            let a = s.alphaComponent
            func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { y + (x - y) * a }
            let b = flatBase
            return NSColor(srgbRed: m(s.redComponent, b.srgbR), green: m(s.greenComponent, b.srgbG), blue: m(s.blueComponent, b.srgbB), alpha: 1)
        }
        func firstColor(_ keys: [String]) -> (String, NSColor)? {
            for k in keys { if let c = rawColor(k) { return (k, c) } }
            return nil
        }

        var chrome: [String: String] = [:], editor: [String: String] = [:]
        for (key, sources) in chromeSources {
            if let (src, c) = firstColor(sources) { chrome[key] = ThemeColor.hex(flatten(c, src)) }
        }
        for (key, src) in editorSources {
            guard let c = rawColor(src) else { continue }
            editor[key] = ThemeColor.hex(alphaEditorKeys.contains(key) ? c : flatten(c, src))
        }

        // Tokens
        struct Entry { var scopes: [String]; var color: NSColor? }
        var entries: [Entry] = []
        var globalForeground: NSColor?
        for item in (root["tokenColors"] as? [Any] ?? []) {
            guard let d = item as? [String: Any], let settings = d["settings"] as? [String: Any],
                  let fg = settings["foreground"] as? String else { continue }
            guard let color = ThemeColor.parse(fg) else {
                let msg = "Unsupported colour '\(fg)' in tokenColors; ignored."
                if !unsupported.contains(msg) { unsupported.append(msg) }
                continue
            }
            var raw: [String] = []
            if let s = d["scope"] as? String { raw = [s] } else if let a = d["scope"] as? [Any] { raw = a.compactMap { $0 as? String } }
            var scopes: [String] = []
            for piece in raw {
                for part in piece.split(separator: ",") {
                    // A descendant selector ("source.php string") matches on its last component.
                    if let last = part.split(whereSeparator: { $0 == " " || $0 == "\t" }).last { scopes.append(String(last)) }
                }
            }
            if d["scope"] == nil { globalForeground = color } else if !scopes.isEmpty { entries.append(Entry(scopes: scopes, color: color)) }
        }
        var tokens: [String: String] = [:]
        for (kind, targets) in tokenScopes {
            var best: (len: Int, idx: Int, color: NSColor)?
            for (idx, e) in entries.enumerated() {
                for s in e.scopes {
                    for t in targets where t == s || t.hasPrefix(s + ".") {
                        if best == nil || (s.count, idx) >= (best!.len, best!.idx) { best = (s.count, idx, e.color!) }
                    }
                }
            }
            if let b = best {
                if b.color.alphaComponent < 0.999 { tokenAlpha.append(kind) }
                tokens[kind] = ThemeColor.hex(NSColor(srgbRed: b.color.srgbR, green: b.color.srgbG, blue: b.color.srgbB, alpha: 1))
            }
        }
        if editor["foreground"] == nil, let g = globalForeground {
            editor["foreground"] = ThemeColor.hex(NSColor(srgbRed: g.srgbR, green: g.srgbG, blue: g.srgbB, alpha: 1))
        }
        let mapped = tokens.count

        var style = ThemeStyle()
        style.islands = false; style.material = "none"
        let raw = Theme(id: ThemeStore.slug(rawName.isEmpty ? fileStem : rawName), name: name, isDark: isDark,
                        chrome: chrome, editor: editor, tokens: tokens, style: style, source: "vscode:\(name)")
        var theme = ThemeDerivation.complete(raw)

        // Contrast nudge for mapped tokens.
        if let bg = theme.editor["background"].flatMap(ThemeColor.parse), let fg = theme.editor["foreground"].flatMap(ThemeColor.parse) {
            for (kind, _) in tokenScopes {
                guard tokens[kind] != nil, let c = theme.tokens[kind].flatMap(ThemeColor.parse) else { continue }
                let before = Contrast.ratio(c, bg)
                guard before < 3 else { continue }
                var cand = c, amount: CGFloat = 0
                while Contrast.ratio(cand, bg) < 3, amount < 1 {
                    amount += 0.05
                    cand = ThemeDerivation.blend(fg, over: c, amount)
                }
                theme.tokens[kind] = ThemeColor.hex(cand)
                notes.append(String(format: "Nudged %@ toward the foreground: %@ → %@ (contrast %.1f:1 → %.1f:1).", kind,
                                    ThemeColor.hex(c), ThemeColor.hex(cand), before, Contrast.ratio(cand, bg)))
            }
        }

        notes.append(contentsOf: unsupported)
        if !flattened.isEmpty { notes.append("Flattened transparency (alpha) over the editor background: \(flattened.joined(separator: ", ")).") }
        if !tokenAlpha.isEmpty { notes.append("Dropped alpha from token colours (alpha is not supported there): \(tokenAlpha.joined(separator: ", ")).") }
        return ImportResult(theme: theme, mappedTokens: mapped, derivedTokens: tokenScopes.count + 1 - mapped, adjustments: notes)
    }
}

private extension NSColor {
    var srgbR: CGFloat { (usingColorSpace(.sRGB) ?? self).redComponent }
    var srgbG: CGFloat { (usingColorSpace(.sRGB) ?? self).greenComponent }
    var srgbB: CGFloat { (usingColorSpace(.sRGB) ?? self).blueComponent }
}
