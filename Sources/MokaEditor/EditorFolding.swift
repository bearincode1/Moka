import AppKit
import MokaCore
import MokaSyntax

struct Fold: Equatable {
    var start: Int
    var end: Int
    var placeholder: String
}

extension CodeEditorView: NSLayoutManagerDelegate {
    // MARK: Public API

    /// Currently folded regions as (start line...end line), zero-based.
    public var foldedRegions: [ClosedRange<Int>] {
        get { folds.map { lineTable.line(of: $0.start)...lineTable.line(of: max($0.start, $0.end - 1)) } }
        set {
            let regions = foldRegions()
            var out: [Fold] = []
            for r in newValue {
                if let reg = regions.first(where: { $0.startLine == r.lowerBound && $0.endLine == r.upperBound }) {
                    out.append(Fold(start: reg.start, end: reg.end, placeholder: reg.placeholder))
                }
            }
            out.sort { $0.start < $1.start }
            var clean: [Fold] = []
            for f in out where clean.last.map({ $0.end <= f.start }) ?? true { clean.append(f) }
            applyFolds(clean)
        }
    }

    public func foldAll() {
        let regions = foldRegions()
        var depth = [Int](repeating: 0, count: regions.count)
        var hasChildren = [Bool](repeating: false, count: regions.count)
        var stack: [Int] = []
        for (i, r) in regions.enumerated() {
            while let t = stack.last, regions[t].end <= r.start { stack.removeLast() }
            depth[i] = stack.count
            if let t = stack.last { hasChildren[t] = true }
            stack.append(i)
        }
        var out: [Fold] = []
        for (i, r) in regions.enumerated() where depth[i] == 1 || (depth[i] == 0 && !hasChildren[i]) {
            out.append(Fold(start: r.start, end: r.end, placeholder: r.placeholder))
        }
        moveCaretOutOfFolds(out)
        applyFolds(out)
    }

    public func unfoldAll() { applyFolds([]) }

    public func toggleFoldAtCaret() {
        if !unfoldAtCaret() { foldAtCaret() }
    }

    // MARK: Internals

    func foldRegions() -> [FoldRegion] {
        if let c = regionCache { return c }
        let ns = storage.mutableString
        let tokens = highlighter.tokens(in: NSRange(location: 0, length: ns.length))
        let r = FoldComputer.regions(text: ns, tokens: tokens, lineStarts: lineTable.starts, language: language)
        regionCache = r
        regionMapDirty = true
        return r
    }

    func foldRegion(startingAtLine line: Int) -> FoldRegion? {
        _ = foldRegions()
        if regionMapDirty {
            regionByLine = [:]
            for r in regionCache ?? [] { regionByLine[lineTable.line(of: r.start)] = r }
            regionMapDirty = false
        }
        return regionByLine[line]
    }

    func fold(atLine line: Int) -> Fold? {
        folds.first { lineTable.line(of: $0.start) == line }
    }

    func foldIndex(containing c: Int) -> Int? {
        var lo = 0, hi = folds.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if c < folds[mid].start { hi = mid - 1 } else if c >= folds[mid].end { lo = mid + 1 } else { return mid }
        }
        return nil
    }

    func applyFolds(_ new: [Fold]) {
        guard new != folds else { return }
        var inv: NSRange?
        func add(_ f: Fold) {
            let end = min(storage.length, f.end)
            let le = storage.length > 0 ? ns.lineRange(for: NSRange(location: min(end, storage.length - 1), length: 0)).upperBound : 0
            let r = NSRange(location: min(f.start, storage.length), length: max(0, max(le, end) - min(f.start, storage.length)))
            inv = inv.map { NSUnionRange($0, r) } ?? r
        }
        folds.forEach(add); new.forEach(add)
        folds = new
        invalidateFoldLayout(inv)
    }

    func invalidateFoldLayout(_ r: NSRange?) {
        if let r, r.length > 0, let lm = editorTextView.layoutManager {
            let c = NSIntersectionRange(r, NSRange(location: 0, length: storage.length))
            lm.invalidateGlyphs(forCharacterRange: c, changeInLength: 0, actualCharacterRange: nil)
            lm.invalidateLayout(forCharacterRange: c, actualCharacterRange: nil)
        }
        editorTextView.needsDisplay = true
        gutter.needsDisplay = true
    }

    func moveCaretOutOfFolds(_ list: [Fold]) {
        let sel = editorTextView.selectedRange()
        for f in list where sel.location > f.start && sel.location < f.end {
            editorTextView.setSelectedRange(NSRange(location: f.start, length: 0))
            return
        }
    }

    func foldRegion(_ r: FoldRegion) {
        var out = folds.filter { !($0.start >= r.start && $0.end <= r.end) }
        out.append(Fold(start: r.start, end: r.end, placeholder: r.placeholder))
        out.sort { $0.start < $1.start }
        moveCaretOutOfFolds(out)
        applyFolds(out)
    }

    func toggleFold(line: Int) {
        if let f = fold(atLine: line) { applyFolds(folds.filter { $0 != f }); return }
        if let r = foldRegion(startingAtLine: line) ?? foldRegions().first(where: { $0.startLine == line }) { foldRegion(r) }
    }

    func foldAtCaret() {
        let loc = editorTextView.selectedRange().location
        let line = lineTable.line(of: loc)
        let cands = foldRegions().filter { ($0.start <= loc && loc <= $0.end || $0.startLine == line) && foldIndex(containing: $0.start) == nil }
        if let r = cands.min(by: { ($0.end - $0.start) < ($1.end - $1.start) }) { foldRegion(r) }
    }

    @discardableResult
    func unfoldAtCaret() -> Bool {
        let loc = editorTextView.selectedRange().location
        let line = lineTable.line(of: loc)
        let keep = folds.filter { !(lineTable.line(of: $0.start) == line || loc == $0.end) }
        if keep.count == folds.count { return false }
        applyFolds(keep)
        return true
    }

    /// Called from the text storage delegate. Unfolds touched folds, shifts the others.
    /// The regions again after a typing pause. A large file's are worked out in the background, with the shifted old
    /// ones showing meanwhile; an edit in between leaves the answer out (it starts another round).
    private func refreshRegions() {
        guard storage.length > Self.backgroundRegionsLength, regionCache != nil else {
            regionCache = nil
            regionMapDirty = true
            gutter.needsDisplay = true
            return
        }
        let round = revision, colours = highlighter
        let text = storage.string, starts = lineTable.starts, language = language
        let tokens = highlighter.tokens(in: NSRange(location: 0, length: storage.length))
        Task.detached(priority: .userInitiated) { [weak self] in
            let regions = FoldComputer.regions(text: text as NSString, tokens: tokens, lineStarts: starts, language: language)
            await MainActor.run {
                guard let self, self.revision == round, self.highlighter === colours else { return }
                self.regionCache = regions
                self.regionMapDirty = true
                self.gutter.needsDisplay = true
            }
        }
    }
    static let backgroundRegionsLength = 200_000

    func foldsDidEdit(_ edited: NSRange, delta: Int) {
        regionCache = regionCache.map { list in
            let oldLoc = edited.location, oldEnd = edited.location + edited.length - delta
            return list.compactMap { r in
                var r = r
                if r.end <= oldLoc { return r }
                if r.start >= oldEnd { r.start += delta; r.end += delta; return r }
                return nil
            }
        }
        regionMapDirty = true
        regionTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.refreshRegions() }
        regionTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)

        guard !folds.isEmpty else { return }
        let oldLoc = edited.location, oldEnd = edited.location + edited.length - delta
        var out: [Fold] = []
        var removed: NSRange?
        for var f in folds {
            if oldLoc <= f.end && oldEnd >= f.start {
                let r = NSRange(location: f.start, length: max(0, f.end - f.start + max(0, delta)))
                removed = removed.map { NSUnionRange($0, r) } ?? r
            } else {
                if f.start >= oldEnd { f.start += delta; f.end += delta }
                out.append(f)
            }
        }
        if let removed {
            folds = out
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let len = self.storage.length
                let loc = min(removed.location, len)
                let end = min(len, NSMaxRange(removed) + 200)
                self.invalidateFoldLayout(NSRange(location: loc, length: max(0, end - loc)))
            }
        } else {
            folds = out
        }
    }

    func foldsSelectionChanged() {
        guard !folds.isEmpty else { return }
        let sel = editorTextView.selectedRange()
        let keep = folds.filter { f in
            let inside = sel.location > f.start && sel.location < f.end
            let insideEnd = sel.length > 0 && NSMaxRange(sel) > f.start && NSMaxRange(sel) < f.end
            return !(inside || insideEnd)
        }
        if keep.count != folds.count { applyFolds(keep) }
    }

    func placeholderRect(for f: Fold) -> NSRect? {
        guard let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer, f.start < storage.length else { return nil }
        let g = lm.glyphIndexForCharacter(at: f.start)
        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        let loc = lm.location(forGlyphAt: g)
        _ = tc
        let o = editorTextView.textContainerOrigin
        return NSRect(x: frag.minX + loc.x + o.x, y: frag.minY + o.y, width: placeholderWidth(f), height: frag.height)
    }

    func placeholderWidth(_ f: Fold) -> CGFloat {
        ceil((f.placeholder as NSString).size(withAttributes: [.font: font]).width) + 8
    }

    /// Unfolds if the click hit a placeholder. Returns true when handled.
    func foldPlaceholderHit(at p: NSPoint) -> Bool {
        for f in folds {
            if let r = placeholderRect(for: f), r.contains(p) {
                applyFolds(folds.filter { $0 != f })
                return true
            }
        }
        return false
    }

    func drawFoldPlaceholders(in dirty: NSRect) {
        guard !folds.isEmpty else { return }
        for f in folds {
            guard var r = placeholderRect(for: f), r.intersects(dirty) else { continue }
            r = r.insetBy(dx: 1, dy: 2)
            theme.gutterText.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.gutterText]
            let s = f.placeholder as NSString
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: r.minX + 3, y: r.minY + (r.height - size.height) / 2), withAttributes: attrs)
        }
    }

    // MARK: NSLayoutManagerDelegate

    public func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                              properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                              characterIndexes charIndexes: UnsafePointer<Int>, font aFont: NSFont,
                              forGlyphRange glyphRange: NSRange) -> Int {
        guard !folds.isEmpty else { return 0 }
        let n = glyphRange.length
        guard n > 0, let first = folds.first, charIndexes[n - 1] >= first.start, charIndexes[0] < folds[folds.count - 1].end else { return 0 }
        var touched = false
        var g = Array(UnsafeBufferPointer(start: glyphs, count: n))
        var pr = Array(UnsafeBufferPointer(start: props, count: n))
        for i in 0..<n {
            guard let fi = foldIndex(containing: charIndexes[i]) else { continue }
            touched = true
            if charIndexes[i] == folds[fi].start { pr[i] = .controlCharacter } else { g[i] = 0; pr[i] = .null }
        }
        guard touched else { return 0 }
        layoutManager.setGlyphs(g, properties: pr, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        return n
    }

    public func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                              forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        if let fi = foldIndex(containing: charIndex) {
            return charIndex == folds[fi].start ? .whitespace : .zeroAdvancement
        }
        return action
    }

    public func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int,
                              for textContainer: NSTextContainer, proposedLineFragment proposedRect: NSRect,
                              glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        if let fi = foldIndex(containing: charIndex), folds[fi].start == charIndex {
            return NSRect(x: 0, y: 0, width: placeholderWidth(folds[fi]), height: proposedRect.height)
        }
        return NSRect(x: 0, y: 0, width: 0, height: proposedRect.height)
    }
}
