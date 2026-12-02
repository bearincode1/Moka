import AppKit

/// Converts the small Markdown subset agents emit (paragraphs, fenced code, `inline code`, **bold**, - / 1. lists,
/// # headings) to an attributed string. Blocks are separated by a single "\n" plus paragraph spacing.
public enum MarkdownRenderer {
    public static func render(_ md: String, font: NSFont, codeFont: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let codeBG = NSColor.labelColor.withAlphaComponent(0.08)
        func para(spacing: CGFloat = 6, head: CGFloat = 0, first: CGFloat = 0, tab: CGFloat? = nil) -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = spacing; p.headIndent = head; p.firstLineHeadIndent = first
            if let tab { p.tabStops = [NSTextTab(textAlignment: .left, location: tab)]; p.defaultTabInterval = tab }
            return p
        }
        func block(_ s: NSAttributedString) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(s)
        }
        var lines = md.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var i = 0
        var paragraph: [String] = []
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let s = inline(paragraph.joined(separator: "\n"), font: font, codeFont: codeFont, codeBG: codeBG)
            s.addAttribute(.paragraphStyle, value: para(), range: NSRange(location: 0, length: s.length))
            block(s)
            paragraph = []
        }
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushParagraph()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[i]); i += 1 }
                let s = NSMutableAttributedString(string: code.joined(separator: "\n"), attributes: [
                    .font: codeFont, .foregroundColor: NSColor.labelColor, .backgroundColor: codeBG,
                    .paragraphStyle: para(spacing: 8, head: 6, first: 6)])
                block(s)
            } else if trimmed.isEmpty {
                flushParagraph()
            } else if let m = listMarker(line) {
                flushParagraph()
                let s = NSMutableAttributedString(string: m.marker + "\t", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
                s.append(inline(m.text, font: font, codeFont: codeFont, codeBG: codeBG))
                s.addAttribute(.paragraphStyle, value: para(spacing: 2, head: 22, first: 6, tab: 22), range: NSRange(location: 0, length: s.length))
                block(s)
            } else if trimmed.hasPrefix("#") {
                flushParagraph()
                let text = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                let s = NSMutableAttributedString(string: text, attributes: [.font: NSFont(descriptor: bold.fontDescriptor, size: font.pointSize + 1) ?? bold,
                                                                              .foregroundColor: NSColor.labelColor, .paragraphStyle: para()])
                block(s)
            } else {
                paragraph.append(line)
            }
            i += 1
        }
        flushParagraph()
        return out
    }

    private static func listMarker(_ line: String) -> (marker: String, text: String)? {
        let t = line.drop { $0 == " " || $0 == "\t" }
        if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("• ") { return ("•", String(t.dropFirst(2))) }
        var digits = ""
        var rest = Substring(t)
        while let c = rest.first, c.isASCII, c.isNumber { digits.append(c); rest = rest.dropFirst() }
        if !digits.isEmpty, digits.count < 4, let d = rest.first, d == "." || d == ")", rest.dropFirst().first == " " {
            return (digits + ".", String(rest.dropFirst(2)))
        }
        return nil
    }

    private static func inline(_ text: String, font: NSFont, codeFont: NSFont, codeBG: NSColor) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let chars = Array(text)
        var i = 0
        var buf = ""
        func flush() { if !buf.isEmpty { out.append(NSAttributedString(string: buf, attributes: base)); buf = "" } }
        func find(_ token: [Character], from: Int) -> Int? {
            var j = from
            while j + token.count <= chars.count {
                if Array(chars[j..<j + token.count]) == token { return j }
                j += 1
            }
            return nil
        }
        while i < chars.count {
            if chars[i] == "`", let end = find(["`"], from: i + 1), end > i + 1 {
                flush()
                out.append(NSAttributedString(string: String(chars[i + 1..<end]), attributes: [
                    .font: codeFont, .foregroundColor: NSColor.labelColor, .backgroundColor: codeBG]))
                i = end + 1
            } else if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "*", let end = find(["*", "*"], from: i + 2), end > i + 2 {
                flush()
                out.append(NSAttributedString(string: String(chars[i + 2..<end]), attributes: [.font: boldFont, .foregroundColor: NSColor.labelColor]))
                i = end + 2
            } else {
                buf.append(chars[i]); i += 1
            }
        }
        flush()
        return out
    }
}
