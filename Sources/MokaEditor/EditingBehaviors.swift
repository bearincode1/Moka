import AppKit
import MokaCore

private let pairs: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125, 34: 34, 39: 39, 96: 96]
private let closers: Set<UInt16> = [41, 93, 125]
private let quotes: Set<UInt16> = [34, 39, 96]

extension CodeEditorView {
    var ns: NSString { storage.mutableString }

    var indentUnit: String {
        settings.insertSpaces ? String(repeating: " ", count: max(1, settings.tabWidth)) : "\t"
    }

    /// Replaces a range going through the undo-aware text system.
    func replace(_ range: NSRange, with s: String, selection: NSRange? = nil) {
        let tv = editorTextView
        guard tv.shouldChangeText(in: range, replacementString: s) else { return }
        storage.replaceCharacters(in: range, with: NSAttributedString(string: s, attributes: tv.typingAttributes))
        tv.didChangeText()
        if let selection { tv.setSelectedRange(selection) }
    }

    private func isWordChar(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 128
    }

    // MARK: Typing

    func handleTyped(_ s: String) -> Bool {
        let u = Array(s.utf16)
        guard u.count == 1 else { return false }
        let c = u[0]
        let text = ns
        let sel = editorTextView.selectedRange()
        let len = text.length
        let next: UInt16 = sel.location + sel.length < len ? text.character(at: sel.location + sel.length) : 0
        let prev: UInt16 = sel.location > 0 ? text.character(at: sel.location - 1) : 0

        if let close = pairs[c], sel.length > 0, !(language == .plain && quotes.contains(c)) {
            let inner = text.substring(with: sel)
            let o = String(utf16CodeUnits: [c], count: 1), cl = String(utf16CodeUnits: [close], count: 1)
            replace(sel, with: o + inner + cl, selection: NSRange(location: sel.location + 1, length: sel.length))
            return true
        }
        if sel.length > 0 { return false }

        // type-over
        if (closers.contains(c) || quotes.contains(c)) && next == c {
            if quotes.contains(c) && prev == c && next == c && sel.location >= 2 && text.character(at: sel.location - 2) == c {
                // fallthrough: typing a third quote
            } else {
                editorTextView.setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                return true
            }
        }
        guard let close = pairs[c] else { return false }
        if quotes.contains(c) {
            if language == .plain || language == .markdown && c != 96 { return false }
            if isWordChar(prev) || prev == c || prev == 92 { return false }
            if language == .php || language == .javascript || language == .typescript { }
        }
        let nextOK = next == 0 || next == 10 || next == 32 || next == 9 || closers.contains(next) || next == 59 || next == 44 || (quotes.contains(next) && next != c)
        guard nextOK else { return false }
        let pair = String(utf16CodeUnits: [c, close], count: 2)
        replace(sel, with: pair, selection: NSRange(location: sel.location + 1, length: 0))
        return true
    }

    func handleBackspace() -> Bool {
        let sel = editorTextView.selectedRange()
        guard sel.length == 0, sel.location > 0, sel.location < ns.length else { return false }
        let prev = ns.character(at: sel.location - 1), next = ns.character(at: sel.location)
        if let close = pairs[prev], close == next {
            replace(NSRange(location: sel.location - 1, length: 2), with: "", selection: NSRange(location: sel.location - 1, length: 0))
            return true
        }
        return false
    }

    func handleNewline() -> Bool {
        let sel = editorTextView.selectedRange()
        let text = ns
        let lineStart = text.lineRange(for: NSRange(location: sel.location, length: 0)).location
        var ws = lineStart
        while ws < sel.location, text.character(at: ws) == 32 || text.character(at: ws) == 9 { ws += 1 }
        let indent = text.substring(with: NSRange(location: lineStart, length: ws - lineStart))
        var k = sel.location
        while k > lineStart, text.character(at: k - 1) == 32 || text.character(at: k - 1) == 9 { k -= 1 }
        let last: UInt16 = k > lineStart ? text.character(at: k - 1) : 0
        let next: UInt16 = sel.location + sel.length < text.length ? text.character(at: sel.location + sel.length) : 0
        var extra = false
        if last == 123 || last == 40 || last == 91 { extra = true }
        if language == .python && last == 58 { extra = true }
        if extra, let close = pairs[last], close == next, sel.length == 0 {
            let s = "\n" + indent + indentUnit + "\n" + indent
            let caret = sel.location + 1 + (indent as NSString).length + (indentUnit as NSString).length
            replace(sel, with: s, selection: NSRange(location: caret, length: 0))
            return true
        }
        let s = "\n" + indent + (extra ? indentUnit : "")
        replace(sel, with: s, selection: NSRange(location: sel.location + (s as NSString).length, length: 0))
        return true
    }

    func handleTab(outdent: Bool) -> Bool {
        let sel = editorTextView.selectedRange()
        let text = ns
        if !outdent && sel.length == 0 {
            let lineStart = text.lineRange(for: NSRange(location: sel.location, length: 0)).location
            let s: String
            if settings.insertSpaces {
                let w = max(1, settings.tabWidth)
                s = String(repeating: " ", count: w - (sel.location - lineStart) % w)
            } else { s = "\t" }
            replace(sel, with: s, selection: NSRange(location: sel.location + (s as NSString).length, length: 0))
            return true
        }
        shiftLines(sel, outdent: outdent)
        return true
    }

    private func selectedLineRange(_ sel: NSRange) -> NSRange {
        var r = sel
        if sel.length > 0, sel.location + sel.length > 0, ns.character(at: sel.location + sel.length - 1) == 10 {
            r.length -= 1
        }
        return ns.lineRange(for: r)
    }

    func shiftLines(_ sel: NSRange, outdent: Bool) {
        let block = selectedLineRange(sel)
        let text = ns.substring(with: block)
        var out = ""
        var total = 0
        var firstDelta = 0
        var idx = 0
        let unit = indentUnit
        let w = max(1, settings.tabWidth)
        text.enumerateSubstrings(in: text.startIndex..., options: [.byLines, .substringNotRequired]) { _, _, enclosing, _ in
            var line = String(text[enclosing])
            if outdent {
                if line.hasPrefix("\t") { line.removeFirst(); total -= 1; if idx == 0 { firstDelta = -1 } }
                else {
                    var n = 0
                    while n < w, line.hasPrefix(" ") { line.removeFirst(); n += 1 }
                    total -= n; if idx == 0 { firstDelta = -n }
                }
            } else if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                line = unit + line
                total += (unit as NSString).length
                if idx == 0 { firstDelta = (unit as NSString).length }
            }
            out += line
            idx += 1
        }
        if out == text { return }
        let newSel: NSRange
        if sel.length == 0 {
            newSel = NSRange(location: max(block.location, sel.location + firstDelta), length: 0)
        } else {
            newSel = NSRange(location: max(block.location, sel.location + firstDelta), length: max(0, sel.length + total - firstDelta))
        }
        replace(block, with: out, selection: newSel)
    }

    // MARK: Comments

    private func commentMarkers() -> (String, String)? {
        switch language {
        case .html, .xml, .markdown: return ("<!--", "-->")
        case .blade: return ("{{--", "--}}")
        case .twig: return ("{#", "#}")
        case .css: return ("/*", "*/")
        case .json, .plain: return nil
        default:
            if let c = language.lineComment { return (c, "") }
            return nil
        }
    }

    public func toggleComment() {
        guard let (open, close) = commentMarkers() else { return }
        let sel = editorTextView.selectedRange()
        let block = selectedLineRange(sel)
        let full = ns.substring(with: block)
        var lines = full.components(separatedBy: "\n")
        let trailingNL = full.hasSuffix("\n")
        if trailingNL { lines.removeLast() }
        let nonBlank = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonBlank.isEmpty else { return }
        let allCommented = nonBlank.allSatisfy { l in
            let t = l.trimmingCharacters(in: .whitespaces)
            return t.hasPrefix(open) && (close.isEmpty || t.hasSuffix(close))
        }
        let minIndent = nonBlank.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        var out: [String] = []
        for l in lines {
            if l.trimmingCharacters(in: .whitespaces).isEmpty { out.append(l); continue }
            if allCommented {
                let indent = String(l.prefix { $0 == " " || $0 == "\t" })
                var body = String(l.dropFirst(indent.count))
                body.removeFirst(open.count)
                if body.hasPrefix(" ") { body.removeFirst() }
                if !close.isEmpty {
                    body.removeLast(close.count)
                    if body.hasSuffix(" ") { body.removeLast() }
                }
                out.append(indent + body)
            } else {
                let idx = l.index(l.startIndex, offsetBy: minIndent)
                let head = l[..<idx], tail = l[idx...]
                out.append(head + open + " " + tail + (close.isEmpty ? "" : " " + close))
            }
        }
        let joined = out.joined(separator: "\n") + (trailingNL ? "\n" : "")
        let delta = (joined as NSString).length - block.length
        let newSel = sel.length == 0
            ? NSRange(location: max(block.location, sel.location + (allCommented ? -(open.count + 1) : open.count + 1)), length: 0)
            : NSRange(location: block.location, length: max(0, block.length + delta - (trailingNL ? 1 : 0)))
        replace(block, with: joined, selection: newSel)
    }

    // MARK: Line operations

    public func duplicateLine() {
        let sel = editorTextView.selectedRange()
        let block = selectedLineRange(sel)
        var text = ns.substring(with: block)
        let atEOFNoNL = !text.hasSuffix("\n")
        if atEOFNoNL { text = "\n" + text }
        let shift = (text as NSString).length
        replace(NSRange(location: NSMaxRange(block), length: 0), with: text,
                selection: NSRange(location: sel.location + shift, length: sel.length))
    }

    public func deleteLine() {
        let sel = editorTextView.selectedRange()
        var block = selectedLineRange(sel)
        if block.length == 0 { return }
        if NSMaxRange(block) == ns.length, block.location > 0, ns.character(at: NSMaxRange(block) - 1) != 10 {
            block = NSRange(location: block.location - 1, length: block.length + 1)
        }
        replace(block, with: "", selection: NSRange(location: min(block.location, ns.length - block.length), length: 0))
    }

    public func moveLine(up: Bool) {
        let sel = editorTextView.selectedRange()
        let text = ns
        let block = selectedLineRange(sel)
        var bEnd = NSMaxRange(block)
        if bEnd > block.location, text.character(at: bEnd - 1) == 10 { bEnd -= 1 }
        let blockText = text.substring(with: NSRange(location: block.location, length: bEnd - block.location))
        if up {
            guard block.location > 0 else { return }
            let prev = text.lineRange(for: NSRange(location: block.location - 1, length: 0))
            let pEnd = prev.location + prev.length - 1
            let prevText = text.substring(with: NSRange(location: prev.location, length: pEnd - prev.location))
            let shift = (prevText as NSString).length + 1
            replace(NSRange(location: prev.location, length: bEnd - prev.location), with: blockText + "\n" + prevText,
                    selection: NSRange(location: sel.location - shift, length: sel.length))
        } else {
            guard bEnd < text.length else { return }
            let next = text.lineRange(for: NSRange(location: bEnd + 1, length: 0))
            var nEnd = NSMaxRange(next)
            if nEnd > next.location, text.character(at: nEnd - 1) == 10 { nEnd -= 1 }
            let nextText = text.substring(with: NSRange(location: next.location, length: nEnd - next.location))
            let shift = (nextText as NSString).length + 1
            replace(NSRange(location: block.location, length: nEnd - block.location), with: nextText + "\n" + blockText,
                    selection: NSRange(location: sel.location + shift, length: sel.length))
        }
    }

    // MARK: Misc

    func goToDefinitionAtCaret() {
        delegate?.editor(self, goToDefinitionAt: editorTextView.selectedRange().location)
    }

    func isIdentChar(_ c: UInt16) -> Bool {
        isWordChar(c) || ((language == .php || language == .blade) && c == 36)
    }

    /// Identifier range around offset (used for cmd-hover link highlight).
    func identifierRange(at offset: Int) -> NSRange? {
        let t = ns
        guard offset >= 0, offset < t.length, isWordChar(t.character(at: offset)) else { return nil }
        var s = offset, e = offset
        while s > 0, isWordChar(t.character(at: s - 1)) { s -= 1 }
        while e < t.length, isWordChar(t.character(at: e)) { e += 1 }
        if s > 0, (language == .php || language == .blade), t.character(at: s - 1) == 36 { s -= 1 }
        return NSRange(location: s, length: e - s)
    }
}
