import AppKit
import IDEmCore
import IDEmSyntax

enum CaretMove { case left, right, up, down, lineStart, lineEnd }

extension CodeEditorView {
    var hasExtraCarets: Bool { !extraSelections.isEmpty }

    func allSelections() -> (ranges: [NSRange], primary: Int) {
        MultiEdit.normalize(extraSelections + [editorTextView.selectedRange()], primary: extraSelections.count)
    }

    /// Normalizes and applies a selection set; `primary` indexes into `ranges`.
    func commitSelections(_ ranges: [NSRange], primary: Int) {
        let n = MultiEdit.normalize(ranges, primary: primary)
        internalSelection = true
        editorTextView.setSelectedRange(n.ranges[n.primary])
        internalSelection = false
        extraSelections = n.ranges.enumerated().filter { $0.offset != n.primary }.map { $0.element }
        editorTextView.needsDisplay = true
    }

    func clearExtraCarets() {
        guard !extraSelections.isEmpty else { return }
        extraSelections = []
        editorTextView.needsDisplay = true
    }

    // MARK: Edits

    func applyMulti(ranges: [NSRange], primary: Int, texts: [String]) {
        let res = MultiEdit.replace(ranges: ranges, with: texts)
        applyingMulti = true
        editorTextView.undoManager?.beginUndoGrouping()
        for e in res.edits { replace(e.range, with: e.text) }
        editorTextView.undoManager?.endUndoGrouping()
        applyingMulti = false
        commitSelections(res.carets, primary: primary)
    }

    func multiInsert(_ s: String) {
        let a = allSelections()
        applyMulti(ranges: a.ranges, primary: a.primary, texts: a.ranges.map { _ in s })
    }

    func multiDelete(forward: Bool) {
        let a = allSelections()
        let exp = forward ? MultiEdit.deleteForwardRanges(text: ns, ranges: a.ranges) : MultiEdit.backspaceRanges(text: ns, ranges: a.ranges)
        let n = MultiEdit.normalize(exp, primary: a.primary)
        applyMulti(ranges: n.ranges, primary: n.primary, texts: n.ranges.map { _ in "" })
    }

    func multiNewline() {
        let a = allSelections()
        let t = ns
        let texts: [String] = a.ranges.map { r in
            let ls = t.lineRange(for: NSRange(location: r.location, length: 0)).location
            var e = ls
            while e < r.location, t.character(at: e) == 32 || t.character(at: e) == 9 { e += 1 }
            return "\n" + t.substring(with: NSRange(location: ls, length: e - ls))
        }
        applyMulti(ranges: a.ranges, primary: a.primary, texts: texts)
    }

    func multiTab() { multiInsert(indentUnit) }

    func multiPaste() {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        let a = allSelections()
        let lines = s.components(separatedBy: "\n")
        let texts = lines.count == a.ranges.count ? lines : a.ranges.map { _ in s }
        applyMulti(ranges: a.ranges, primary: a.primary, texts: texts)
    }

    func multiCopy() {
        let parts = allSelections().ranges.filter { $0.length > 0 }.map { ns.substring(with: $0) }
        guard !parts.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(parts.joined(separator: "\n"), forType: .string)
    }

    func multiCut() { multiCopy(); multiDelete(forward: true) }

    func multiMove(_ m: CaretMove, extend: Bool) {
        let a = allSelections()
        let len = storage.length
        let out: [NSRange] = a.ranges.map { r in
            func result(_ pos: Int) -> NSRange {
                let p = min(max(0, pos), len)
                if !extend { return NSRange(location: p, length: 0) }
                let s = min(r.location, p), e = max(NSMaxRange(r), p)
                return NSRange(location: s, length: e - s)
            }
            switch m {
            case .left:
                if r.length > 0 && !extend { return NSRange(location: r.location, length: 0) }
                return result(extend ? r.location - 1 : r.location - 1)
            case .right:
                if r.length > 0 && !extend { return NSRange(location: NSMaxRange(r), length: 0) }
                return result(NSMaxRange(r) + 1)
            case .up, .down:
                let pos = m == .up ? r.location : NSMaxRange(r)
                let line = lineTable.line(of: pos)
                let col = pos - lineTable.lineStart(line)
                let tl = line + (m == .up ? -1 : 1)
                if tl < 0 { return result(0) }
                if tl >= lineTable.lineCount { return result(len) }
                return result(lineTable.offset(line: tl, character: col))
            case .lineStart: return result(lineTable.lineStart(lineTable.line(of: r.location)))
            case .lineEnd: return result(lineTable.offset(line: lineTable.line(of: NSMaxRange(r)), character: 1 << 30))
            }
        }
        commitSelections(out, primary: a.primary)
        editorTextView.scrollRangeToVisible(editorTextView.selectedRange())
    }

    // MARK: Selection commands

    private func currentNeedle() -> NSRange? {
        let sel = editorTextView.selectedRange()
        if sel.length > 0 { return sel }
        if let r = identifierRange(at: sel.location) { return r }
        if sel.location > 0, let r = identifierRange(at: sel.location - 1) { return r }
        return nil
    }

    /// Ctrl-G: select word, then add the next occurrence.
    public func selectNextOccurrence() {
        let sel = editorTextView.selectedRange()
        guard let needleRange = currentNeedle() else { return }
        if sel.length == 0 { editorTextView.setSelectedRange(needleRange); return }
        let needle = ns.substring(with: needleRange)
        let all = allSelections().ranges
        guard let r = MultiEdit.nextOccurrence(in: ns, needle: needle, from: NSMaxRange(sel), excluding: all) else { return }
        commitSelections(all + [r], primary: all.count)
        editorTextView.scrollRangeToVisible(r)
    }

    /// Ctrl-Cmd-G: select all occurrences.
    public func selectAllOccurrences() {
        guard let nr = currentNeedle() else { return }
        let found = MultiEdit.allOccurrences(in: ns, needle: ns.substring(with: nr))
        guard !found.isEmpty else { return }
        let idx = found.firstIndex(where: { NSIntersectionRange($0, nr).length > 0 || $0 == nr }) ?? found.count - 1
        commitSelections(found, primary: idx)
    }

    // MARK: Option-click

    func beginOptionMouse() -> [NSRange] {
        optionMouse = true
        return extraSelections + [editorTextView.selectedRange()]
    }

    func endOptionMouse(before: [NSRange]) {
        optionMouse = false
        let tv = editorTextView
        let rs = tv.selectedRanges.map { $0.rangeValue }
        if rs.count > 1 {
            commitSelections(rs, primary: rs.count - 1)
        } else if let sel = rs.first {
            if sel.length == 0, before.count > 1, let existing = before.firstIndex(where: { $0.length == 0 && $0.location == sel.location }) {
                var b = before; b.remove(at: existing)
                commitSelections(b, primary: b.count - 1)
            } else {
                commitSelections(before + [sel], primary: before.count)
            }
        }
    }

    // MARK: Drawing

    func caretRect(at o: Int) -> NSRect? {
        guard let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer else { return nil }
        let len = storage.length
        let origin = editorTextView.textContainerOrigin
        if foldIndex(containing: o).map({ folds[$0].start != o }) == true { return nil }
        if o >= len {
            if len == 0 || ns.character(at: len - 1) == 10 {
                let r = lm.extraLineFragmentRect
                guard r.height > 0 else { return nil }
                return NSRect(x: r.minX + tc.lineFragmentPadding + origin.x, y: r.minY + origin.y, width: 1.5, height: r.height)
            }
            let g = lm.glyphIndexForCharacter(at: len - 1)
            let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            let loc = lm.location(forGlyphAt: g)
            let w = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc).width
            return NSRect(x: frag.minX + loc.x + w + origin.x, y: frag.minY + origin.y, width: 1.5, height: frag.height)
        }
        let g = lm.glyphIndexForCharacter(at: o)
        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        let loc = lm.location(forGlyphAt: g)
        return NSRect(x: frag.minX + loc.x + origin.x, y: frag.minY + origin.y, width: 1.5, height: frag.height)
    }

    func drawExtraSelectionBackgrounds(in dirty: NSRect) {
        guard !extraSelections.isEmpty, let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer else { return }
        theme.selection.setFill()
        let origin = editorTextView.textContainerOrigin
        for r in extraSelections where r.length > 0 && NSMaxRange(r) <= storage.length {
            let gr = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            lm.enumerateEnclosingRects(forGlyphRange: gr, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { rect, _ in
                var x = rect; x.origin.x += origin.x; x.origin.y += origin.y
                if x.intersects(dirty) { x.fill() }
            }
        }
    }

    func drawExtraCarets(in dirty: NSRect) {
        guard !extraSelections.isEmpty else { return }
        theme.foreground.setFill()
        for r in extraSelections {
            let o = r.length > 0 ? NSMaxRange(r) : r.location
            if let rect = caretRect(at: min(o, storage.length)), rect.intersects(dirty) { rect.fill() }
        }
    }
}
