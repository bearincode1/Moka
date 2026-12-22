import AppKit
import MokaCore
import MokaSyntax

/// Converts the Markdown agents emit to an attributed string: headings, **bold**, *italic*, ~~strike~~, `inline code` (rounded
/// pill), fenced code blocks (highlighted with MokaSyntax by fence language), bullet / numbered lists with hanging indents and
/// nesting, block quotes, tables (`NSTextTable`, cells keep their inline Markdown), links, and file paths / `file:line` as links (scheme `moka-file`, see `fileTarget`).
/// All colours are dynamic theme colours; blocks are separated by "\n" with paragraph spacing before.
public enum MarkdownRenderer {
    public static let fileScheme = "moka-file"

    /// The (path, 1-based line) a link produced by the renderer points to, nil for any other URL.
    public static func fileTarget(from url: URL) -> (path: String, line: Int)? {
        guard url.scheme == fileScheme, let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard let p = c.queryItems?.first(where: { $0.name == "path" })?.value, !p.isEmpty else { return nil }
        let line = c.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init) ?? 1
        return (p, max(1, line))
    }

    static func fileURL(path: String, line: Int?) -> URL? {
        var c = URLComponents()
        c.scheme = fileScheme
        c.host = "open"
        c.queryItems = [URLQueryItem(name: "path", value: path)] + (line.map { [URLQueryItem(name: "line", value: String($0))] } ?? [])
        return c.url
    }

    private enum Kind { case paragraph, list, code, heading, quote, table }

    /// Breathing room around inline-code pills without touching the text: kern after the pill's last glyph and after
    /// the glyph before it (see `RichLayoutManager`, which draws the pill inside that gap).
    static func spacePills(_ s: NSMutableAttributedString) {
        var ranges: [NSRange] = []
        s.enumerateAttribute(.mokaPill, in: NSRange(location: 0, length: s.length), options: []) { v, r, _ in if v != nil { ranges.append(r) } }
        let ns = s.string as NSString
        let noLeading = CharacterSet(charactersIn: "([{\u{201C}\"")
        let noTrailing = CharacterSet(charactersIn: ",.;:)]}!?\u{201D}\"")
        for r in ranges {
            // Pad only where the pill meets words or spaces, not before closing punctuation or after openers.
            let next = NSMaxRange(r) < ns.length ? ns.character(at: NSMaxRange(r)) : nil
            if next.flatMap({ Unicode.Scalar($0) }).map({ noTrailing.contains($0) }) != true {
                s.addAttribute(.kern, value: pillGap, range: NSRange(location: NSMaxRange(r) - 1, length: 1))
            }
            if r.location > 0, s.attribute(.mokaPill, at: r.location - 1, effectiveRange: nil) == nil {
                let prev = Unicode.Scalar(ns.character(at: r.location - 1))
                if prev.map({ noLeading.contains($0) }) != true {
                    s.addAttribute(.kern, value: pillGap, range: NSRange(location: r.location - 1, length: 1))
                }
            }
        }
    }
    static let pillGap: CGFloat = 6

    /// The blocks of one text that is rendered again as it grows. Tables are left out: their cells share a table object.
    final class BlockCache {
        private var font: NSFont?, codeFont: NSFont?
        private var known: [String: NSAttributedString] = [:]
        private var used: [String: NSAttributedString] = [:]
        private(set) var rendered = 0

        fileprivate func begin(font: NSFont, codeFont: NSFont) {
            if font != self.font || codeFont != self.codeFont { known = [:] }
            self.font = font; self.codeFont = codeFont
        }
        /// Only the blocks still in the text stay.
        fileprivate func end() { known = used; used = [:] }

        fileprivate func block(_ key: String, _ make: () -> NSMutableAttributedString) -> NSMutableAttributedString {
            let block = known[key] ?? used[key] ?? { rendered += 1; return NSAttributedString(attributedString: make()) }()
            used[key] = block
            return NSMutableAttributedString(attributedString: block)
        }
    }

    public static func render(_ md: String, font: NSFont, codeFont: NSFont) -> NSAttributedString {
        render(md, font: font, codeFont: codeFont, blocks: nil)
    }

    static func render(_ md: String, font: NSFont, codeFont: NSFont, blocks: BlockCache?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let codeFont = NSFont(descriptor: codeFont.fontDescriptor, size: max(10, font.pointSize - 1)) ?? codeFont
        var prev: Kind?
        let r = Renderer(font: font, codeFont: codeFont)
        blocks?.begin(font: font, codeFont: codeFont)
        defer { blocks?.end() }
        func cached(_ key: String, _ make: () -> NSMutableAttributedString) -> NSMutableAttributedString {
            blocks?.block(key, make) ?? make()
        }

        func block(_ s: NSMutableAttributedString, _ kind: Kind) {
            guard s.length > 0 else { return }
            var before: CGFloat = 0
            if let prev {
                if prev == .list && kind == .list { before = 4 }
                else if prev == .code || kind == .code { before = 16 }
                else if prev == .heading { before = 5 }
                else if kind == .heading { before = 16 }
                else { before = 10 }
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            if kind == .table {
                // Spacing before only the first cell would misalign the header row: space the whole table instead.
                if let cell = (s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock {
                    cell.table.setWidth(before, type: .absoluteValueType, for: .margin, edge: .minY)
                }
                out.append(s)
                prev = kind
                return
            }
            let ns = s.string as NSString
            let first = ns.paragraphRange(for: NSRange(location: 0, length: 0))
            let style = ((s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.paragraphSpacingBefore = before
            s.addAttribute(.paragraphStyle, value: style, range: first)
            out.append(s)
            prev = kind
        }

        var lines = md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        var i = 0
        var paragraph: [String] = []
        // The list item being built (continuation lines extend it).
        var item: (marker: String, text: String, level: Int)?

        func flushItem() {
            guard let it = item else { return }
            block(cached("l\(it.level) \(it.marker) \(it.text)") { r.listItem(marker: it.marker, text: it.text, level: it.level) }, .list)
            item = nil
        }
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let text = paragraph.joined(separator: "\n")
            block(cached("p" + text) { r.paragraph(text) }, .paragraph)
            paragraph = []
        }
        func flushAll() { flushParagraph(); flushItem() }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushAll()
                let fence = String(trimmed.prefix(3))
                let tag = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[i]); i += 1 }
                let text = code.joined(separator: "\n")
                block(cached("c\(tag)\n\(text)") { r.codeBlock(text, tag: tag) }, .code)
            } else if trimmed.isEmpty {
                flushAll()
            } else if trimmed.hasPrefix("#"), let h = heading(trimmed) {
                flushAll()
                block(cached("h\(h.level) \(h.text)") { r.heading(h.text, level: h.level) }, .heading)
            } else if trimmed.hasPrefix(">") {
                flushAll()
                var q: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    var t = lines[i].trimmingCharacters(in: .whitespaces).dropFirst()
                    if t.first == " " { t = t.dropFirst() }
                    q.append(String(t)); i += 1
                }
                i -= 1
                block(r.quote(q.joined(separator: "\n")), .quote)
            } else if trimmed.hasPrefix("|") {
                flushAll()
                var rows: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { rows.append(lines[i].trimmingCharacters(in: .whitespaces)); i += 1 }
                i -= 1
                block(r.table(rows), .table)
            } else if ["---", "***", "___"].contains(trimmed) {
                flushAll()
            } else if let m = listMarker(line) {
                flushAll()
                item = (m.marker, m.text, m.level)
            } else if item != nil, line.hasPrefix(" ") || line.hasPrefix("\t") {
                item!.text += "\n" + trimmed
            } else {
                flushItem()
                paragraph.append(line)
            }
            i += 1
        }
        flushAll()
        spacePills(out)
        return out
    }

    /// A table row's cells: split on `|` outside inline code, `\|` kept as a literal pipe, outer pipes dropped.
    static func tableCells(_ row: String) -> [String] {
        var cells: [String] = []
        var cur = ""
        var inCode = false
        var chars = Array(row.trimmingCharacters(in: .whitespaces))[...]
        if chars.first == "|" { chars = chars.dropFirst() }
        var i = chars.startIndex
        while i < chars.endIndex {
            let c = chars[i]
            if c == "\\", i + 1 < chars.endIndex, chars[i + 1] == "|" { cur.append(inCode ? "\\|" : "|"); i += 2; continue }
            if c == "`" { inCode.toggle() }
            if c == "|", !inCode { cells.append(cur); cur = "" } else { cur.append(c) }
            i += 1
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty || cells.isEmpty { cells.append(cur) }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `|---|:--:|`: every cell is dashes with optional alignment colons.
    static func isDelimiterRow(_ cells: [String]) -> Bool {
        !cells.isEmpty && cells.allSatisfy { c in c.contains("-") && c.allSatisfy { "-: ".contains($0) } }
    }

    private static func heading(_ t: String) -> (level: Int, text: String)? {
        let hashes = t.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), t.dropFirst(hashes.count).first == " " else { return nil }
        return (hashes.count, t.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces))
    }

    static func listMarker(_ line: String) -> (marker: String, text: String, level: Int)? {
        var indent = 0
        var rest = Substring(line)
        while let c = rest.first, c == " " || c == "\t" { indent += c == "\t" ? 4 : 1; rest = rest.dropFirst() }
        let level = min(4, indent / 2)
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") || rest.hasPrefix("• ") {
            return (["•", "◦", "▪", "▪", "▪"][level], String(rest.dropFirst(2)), level)
        }
        var digits = ""
        var r2 = rest
        while let c = r2.first, c.isASCII, c.isNumber { digits.append(c); r2 = r2.dropFirst() }
        if !digits.isEmpty, digits.count < 4, let d = r2.first, d == "." || d == ")", r2.dropFirst().first == " " {
            return (digits + ".", String(r2.dropFirst(2)), level)
        }
        return nil
    }

    // MARK: Block builders

    private struct Renderer {
        let font: NSFont
        let codeFont: NSFont

        func style(_ f: (NSMutableParagraphStyle) -> Void = { _ in }) -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 3.5
            p.paragraphSpacing = 0
            f(p)
            return p
        }

        func paragraph(_ text: String) -> NSMutableAttributedString {
            let s = inline(text, base: Style())
            s.addAttribute(.paragraphStyle, value: style(), range: NSRange(location: 0, length: s.length))
            return s
        }

        func heading(_ text: String, level: Int) -> NSMutableAttributedString {
            let size = font.pointSize + [6, 4, 2, 1, 0, 0][level - 1]
            var st = Style(); st.bold = true; st.size = size
            let s = inline(text, base: st)
            s.addAttribute(.paragraphStyle, value: style(), range: NSRange(location: 0, length: s.length))
            return s
        }

        func listItem(marker: String, text: String, level: Int) -> NSMutableAttributedString {
            let base: CGFloat = 6 + CGFloat(level) * 22
            let hang: CGFloat = base + 20
            let s = NSMutableAttributedString(string: marker + "\t", attributes: [.font: font, .foregroundColor: TX.secondary])
            s.append(inline(text, base: Style()))
            s.addAttribute(.paragraphStyle, value: style { p in
                p.firstLineHeadIndent = base; p.headIndent = hang
                p.tabStops = [NSTextTab(textAlignment: .left, location: hang)]; p.defaultTabInterval = hang
            }, range: NSRange(location: 0, length: s.length))
            return s
        }

        func quote(_ text: String) -> NSMutableAttributedString {
            var st = Style(); st.color = TX.secondary
            let s = inline(text, base: st)
            s.addAttribute(.mokaQuote, value: true, range: NSRange(location: 0, length: s.length))
            s.addAttribute(.paragraphStyle, value: style { $0.firstLineHeadIndent = UI.Space.l; $0.headIndent = UI.Space.l }, range: NSRange(location: 0, length: s.length))
            return s
        }

        /// A real text table: one paragraph per cell, each in an `NSTextTableBlock`, so long cells wrap inside their
        /// column and cells keep their inline Markdown. The first row is the header (bold, on a tinted panel); the
        /// delimiter row (`|---|:--:|`) sets each column's alignment.
        func table(_ rows: [String]) -> NSMutableAttributedString {
            var parsed = rows.map(MarkdownRenderer.tableCells)
            var alignments: [NSTextAlignment] = []
            if let d = parsed.firstIndex(where: MarkdownRenderer.isDelimiterRow) {
                alignments = parsed[d].map { c in
                    let l = c.hasPrefix(":"), r = c.hasSuffix(":")
                    return l && r ? .center : r ? .right : .left
                }
                parsed.remove(at: d)
            }
            let cols = parsed.map(\.count).max() ?? 0
            let out = NSMutableAttributedString()
            guard cols > 0 else { return out }
            let table = NSTextTable()
            table.numberOfColumns = cols
            table.layoutAlgorithm = .automaticLayoutAlgorithm
            table.collapsesBorders = true
            table.hidesEmptyCells = false
            // A full-width table's right border would sit on the view's edge and be clipped.
            table.setWidth(1, type: .absoluteValueType, for: .margin, edge: .maxX)
            for (row, cells) in parsed.enumerated() {
                for col in 0..<cols {
                    let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: col, columnSpan: 1)
                    cell.setWidth(1, type: .absoluteValueType, for: .border)
                    cell.setBorderColor(TX.border)
                    cell.setWidth(UI.Space.s, type: .absoluteValueType, for: .padding, edge: .minX)
                    cell.setWidth(UI.Space.s, type: .absoluteValueType, for: .padding, edge: .maxX)
                    cell.setWidth(UI.Space.xs, type: .absoluteValueType, for: .padding, edge: .minY)
                    cell.setWidth(UI.Space.xs, type: .absoluteValueType, for: .padding, edge: .maxY)
                    cell.verticalAlignment = .topAlignment
                    if row == 0 { cell.backgroundColor = TX.codeBlock }
                    var st = Style(); st.bold = row == 0
                    let text = col < cells.count ? cells[col] : ""
                    let s = text.isEmpty ? NSMutableAttributedString(string: " ", attributes: attrs(st)) : inline(text, base: st)
                    let last = row == parsed.count - 1 && col == cols - 1
                    // The last cell's paragraph is ended by the "\n" that separates the next block.
                    if !last { s.append(NSAttributedString(string: "\n", attributes: attrs(st))) }
                    s.addAttribute(.paragraphStyle, value: style { p in
                        p.textBlocks = [cell]
                        p.alignment = col < alignments.count ? alignments[col] : .left
                    }, range: NSRange(location: 0, length: s.length))
                    out.append(s)
                }
            }
            return out
        }

        func codeBlock(_ code: String, tag: String) -> NSMutableAttributedString {
            let s = SyntaxPalette.highlight(code.isEmpty ? " " : code, language: SyntaxPalette.language(forFence: tag), font: codeFont)
            let all = NSRange(location: 0, length: s.length)
            s.addAttribute(.mokaBlock, value: true, range: all)
            s.addAttribute(.paragraphStyle, value: style { p in
                p.lineSpacing = 2.5; p.firstLineHeadIndent = 14; p.headIndent = 14; p.tailIndent = -14
                p.lineBreakMode = .byCharWrapping
            }, range: all)
            return s
        }

        // MARK: Inline

        struct Style {
            var bold = false, italic = false, strike = false
            var color: NSColor = TX.text
            var size: CGFloat?
            var link: URL?
        }

        func fontFor(_ st: Style) -> NSFont {
            var f = st.size.flatMap { NSFont(descriptor: font.fontDescriptor, size: $0) } ?? font
            if st.bold { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
            if st.italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            return f
        }

        func attrs(_ st: Style) -> [NSAttributedString.Key: Any] {
            var a: [NSAttributedString.Key: Any] = [.font: fontFor(st), .foregroundColor: st.color]
            if st.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let l = st.link { a[.link] = l }
            return a
        }

        func inline(_ text: String, base: Style) -> NSMutableAttributedString {
            let out = NSMutableAttributedString()
            let chars = Array(text)
            var i = 0
            var buf = ""
            func flush() {
                guard !buf.isEmpty else { return }
                out.append(linkify(buf, base: base))
                buf = ""
            }
            func find(_ token: [Character], from: Int) -> Int? {
                var j = from
                while j + token.count <= chars.count {
                    if chars[j] == "\\" { j += 2; continue }
                    if Array(chars[j..<j + token.count]) == token { return j }
                    j += 1
                }
                return nil
            }
            func isWordChar(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
            while i < chars.count {
                let c = chars[i]
                if c == "\\", i + 1 < chars.count, "\\`*_{}[]()#+-.!~|>".contains(chars[i + 1]) {
                    buf.append(chars[i + 1]); i += 2; continue
                }
                if c == "`" {
                    var n = 1
                    while i + n < chars.count, chars[i + n] == "`" { n += 1 }
                    let ticks = [Character](repeating: "`", count: n)
                    if let end = find(ticks, from: i + n), end > i + n {
                        flush()
                        out.append(codeSpan(String(chars[i + n..<end]).trimmingCharacters(in: n > 1 ? .whitespaces : CharacterSet()), base: base))
                        i = end + n
                        continue
                    }
                }
                if (c == "*" || c == "_"), i + 1 < chars.count, chars[i + 1] == c {
                    let tok = [c, c]
                    if !(c == "_" && isWordChar(i > 0 ? chars[i - 1] : nil)), let end = find(tok, from: i + 2), end > i + 2,
                       chars[i + 2] != " " {
                        flush()
                        var st = base; st.bold = true
                        out.append(inline(String(chars[i + 2..<end]), base: st))
                        i = end + 2
                        continue
                    }
                }
                if c == "~", i + 1 < chars.count, chars[i + 1] == "~", let end = find(["~", "~"], from: i + 2), end > i + 2 {
                    flush()
                    var st = base; st.strike = true
                    out.append(inline(String(chars[i + 2..<end]), base: st))
                    i = end + 2
                    continue
                }
                if (c == "*" || c == "_"), i + 1 < chars.count, chars[i + 1] != " ", chars[i + 1] != c,
                   !(c == "_" && isWordChar(i > 0 ? chars[i - 1] : nil)),
                   let end = find([c], from: i + 1), end > i + 1, chars[end - 1] != " ",
                   !(c == "_" && isWordChar(end + 1 < chars.count ? chars[end + 1] : nil)) {
                    flush()
                    var st = base; st.italic = true
                    out.append(inline(String(chars[i + 1..<end]), base: st))
                    i = end + 1
                    continue
                }
                if c == "[", let close = find(["]"], from: i + 1), close + 1 < chars.count, chars[close + 1] == "(",
                   let paren = find([")"], from: close + 2) {
                    let label = String(chars[i + 1..<close]), target = String(chars[close + 2..<paren]).trimmingCharacters(in: .whitespaces)
                    var st = base
                    if !target.isEmpty { st.link = linkURL(target) }
                    if st.link != nil { st.color = TX.accent }
                    flush()
                    out.append(inline(label, base: st))
                    i = paren + 1
                    continue
                }
                buf.append(c); i += 1
            }
            flush()
            return out
        }

        func codeSpan(_ code: String, base: Style) -> NSAttributedString {
            var a: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: base.color, .mokaPill: true]
            if let (path, line) = FilePath.detect(code, strict: false) {
                a[.link] = MarkdownRenderer.fileURL(path: path, line: line)
                a[.foregroundColor] = TX.accent
            } else if let l = base.link { a[.link] = l; a[.foregroundColor] = TX.accent }
            return NSAttributedString(string: code, attributes: a)
        }

        /// Where a Markdown link goes: a file unless the target is a URL. `Service.php:302` reads as a URL whose scheme
        /// is "Service.php", so files are tried first.
        func linkURL(_ raw: String) -> URL? {
            let target = raw.hasPrefix("<") && raw.hasSuffix(">") ? String(raw.dropFirst().dropLast()) : raw
            if let (path, line) = FilePath.detect(target, strict: false) { return MarkdownRenderer.fileURL(path: path, line: line) }
            let url = URL(string: target)
            if let url, url.scheme != nil, !url.isFileURL { return url }
            var (path, line) = FilePath.splitLine(target)
            if url?.isFileURL == true { path = String(path.dropFirst("file://".count)) }
            return MarkdownRenderer.fileURL(path: path.removingPercentEncoding ?? path, line: line)
        }

        /// Plain text with http(s) URLs and file paths turned into accent-coloured links.
        func linkify(_ text: String, base: Style) -> NSAttributedString {
            let out = NSMutableAttributedString(string: text, attributes: attrs(base))
            guard base.link == nil else { return out }
            let ns = text as NSString
            for m in FilePath.urlRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                var r = m.range
                while r.length > 1, ".,;:)".contains(ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1))) { r.length -= 1 }
                if let u = URL(string: ns.substring(with: r)) {
                    out.addAttributes([.link: u, .foregroundColor: TX.accent], range: r)
                }
            }
            for m in FilePath.regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if out.attribute(.link, at: m.range.location, effectiveRange: nil) != nil { continue }
                let raw = ns.substring(with: m.range(at: 1))
                guard FilePath.looksLikeFile(raw) else { continue }
                out.addAttributes([.link: MarkdownRenderer.fileURL(path: raw, line: FilePath.line(m, in: ns)) as Any, .foregroundColor: TX.accent],
                                  range: m.range)
            }
            return out
        }
    }

    /// File path / `path:line` (also `path:12-34`, `path:12:5`, `path#L12-L34`) detection shared by prose and code spans.
    enum FilePath {
        static let known: Set<String> = ["swift", "php", "js", "jsx", "ts", "tsx", "mjs", "py", "md", "json", "yml", "yaml", "html", "css", "scss",
                                         "java", "kt", "go", "rs", "c", "h", "m", "mm", "cpp", "hpp", "sh", "sql", "xml", "gradle", "txt", "toml",
                                         "rb", "vue", "twig", "lock", "env", "plist", "properties", "cs", "dart", "ini", "cfg", "conf", "log", "csv"]
        static let regex = try! NSRegularExpression(pattern: #"(?<![\w/.@:-])((?:~?/)?(?:[A-Za-z0-9_.@+-]+/)*[A-Za-z0-9_@+-][A-Za-z0-9_.@+-]*\.[A-Za-z][A-Za-z0-9]{0,7})(?::(\d+)(?:[-–:]\d+)?|#L(\d+)(?:-L?\d+)?)?(?![\w/-])"#)
        private static let lineSuffix = try! NSRegularExpression(pattern: #"(?::(\d+)(?:[-–:]\d+)?|#L(\d+)(?:-L?\d+)?)$"#)
        /// Names that look like a JavaScript file but are a product.
        static let products: Set<String> = ["node.js", "next.js", "vue.js", "nuxt.js", "react.js", "express.js", "nest.js", "three.js", "d3.js",
                                            "chart.js", "ember.js", "backbone.js", "alpine.js", "discord.js", "socket.io"]
        static let urlRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>"')\]]+"#)

        static func looksLikeFile(_ s: String) -> Bool {
            guard !s.hasPrefix("http") else { return false }
            let ext = (s as NSString).pathExtension.lowercased()
            if s.contains("/") { return !ext.isEmpty }
            return known.contains(ext) && !products.contains(s.lowercased())
        }

        /// The (first) line a match of `regex` names.
        static func line(_ m: NSTextCheckingResult, in ns: NSString) -> Int? {
            [2, 3].map { m.range(at: $0) }.first { $0.location != NSNotFound }.flatMap { Int(ns.substring(with: $0)) }
        }

        /// A path of any shape (spaces, no extension) and the line its end names.
        static func splitLine(_ s: String) -> (String, Int?) {
            let ns = s as NSString
            guard let m = lineSuffix.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return (s, nil) }
            let r = [1, 2].map { m.range(at: $0) }.first { $0.location != NSNotFound }
            return (ns.substring(to: m.range.location), r.flatMap { Int(ns.substring(with: $0)) })
        }

        /// (path, line) when the whole string is a file path with an optional `:line`.
        static func detect(_ s: String, strict: Bool) -> (String, Int?)? {
            let ns = s as NSString
            guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
            guard m.range.location == 0, m.range.length == ns.length else { return nil }
            let p = ns.substring(with: m.range(at: 1))
            guard looksLikeFile(p) else { return nil }
            return (p, line(m, in: ns))
        }
    }
}
