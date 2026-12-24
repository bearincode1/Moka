import AppKit
import MokaCore

final class EditorTextView: NSTextView {
    weak var owner: CodeEditorView?
    private var lastLineRect = NSRect.zero
    private var trackingArea: NSTrackingArea?
    private var linkRange: NSRange?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let extend = owner?.contextMenuExtender {
            if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
            let mark = menu.items.count
            extend(menu)
            // The host's items go first, where the user looks.
            let added = Array(menu.items[mark...])
            for (i, item) in added.enumerated() { menu.removeItem(item); menu.insertItem(item, at: i) }
        }
        return menu
    }

    // MARK: Key handling

    private func modifiers(_ e: NSEvent) -> NSEvent.ModifierFlags {
        e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
    }

    override func keyDown(with event: NSEvent) {
        // First for Vim when it ends an insert: one Escape closes the suggestions too.
        if let vim = owner?.vim, vim.mode != .insert || event.keyCode == 53, vim.take(event) { return }
        if let o = owner, o.completion.handleKey(event) || o.signature.handleKey(event) { return }
        // ⇧⌥F and ⇧⌥O are commands there, and characters to the system.
        if owner?.settings.keymap == .vscode, modifiers(event) == [.option, .shift], NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let o = owner, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let m = modifiers(event)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if m == .control && event.keyCode == 49 { o.triggerCompletion(); return true }
        if m == .control, let vim = o.vim, vim.take(event) { return true }
        if o.settings.keymap == .vscode { return o.performVSCodeKey(m, chars, event.keyCode) || super.performKeyEquivalent(with: event) }
        if m == .command || m == [.command, .shift] {
            let shift = m.contains(.shift)
            if chars == "-" || chars == "_" { if shift { o.foldAll() } else { o.foldAtCaret() }; return true }
            if chars == "=" || chars == "+" { if shift { o.unfoldAll() } else { o.unfoldAtCaret() }; return true }
        }
        if m == .command {
            switch chars {
            case "/": o.toggleComment(); return true
            case "d": o.duplicateLine(); return true
            case "y": o.deleteLine(); return true
            case "b": o.goToDefinitionAtCaret(); return true
            case "l": o.showGoToLine(); return true
            case "f": o.performFind(); return true
            default: break
            }
            if event.keyCode == 51 { o.deleteLine(); return true }
        } else if m == .control && chars == "g" {
            o.selectNextOccurrence(); return true
        } else if m == [.control, .command] && chars == "g" {
            o.selectAllOccurrences(); return true
        } else if m == [.command, .option] && chars == "f" {
            o.performFindReplace(); return true
        } else if m == [.option, .shift] {
            if event.keyCode == 126 { o.moveLine(up: true); return true }
            if event.keyCode == 125 { o.moveLine(up: false); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Editing commands

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let o = owner, let s = string as? String ?? (string as? NSAttributedString)?.string,
           replacementRange.location == NSNotFound {
            if o.hasExtraCarets { o.multiInsert(s); return }
            if o.handleTyped(s) { return }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func deleteBackward(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiDelete(forward: false); return }
        if let o = owner, o.handleBackspace() { return }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiDelete(forward: true); return }
        super.deleteForward(sender)
    }

    override func paste(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiPaste(); return }
        super.paste(sender)
    }
    override func copy(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiCopy(); return }
        super.copy(sender)
    }
    override func cut(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiCut(); return }
        super.cut(sender)
    }
    override func cancelOperation(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.clearExtraCarets(); return }
        super.cancelOperation(sender)
    }

    override func moveLeft(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.left, extend: false) } else { super.moveLeft(sender) } }
    override func moveRight(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.right, extend: false) } else { super.moveRight(sender) } }
    override func moveUp(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.up, extend: false) } else { super.moveUp(sender) } }
    override func moveDown(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.down, extend: false) } else { super.moveDown(sender) } }
    override func moveLeftAndModifySelection(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.left, extend: true) } else { super.moveLeftAndModifySelection(sender) } }
    override func moveRightAndModifySelection(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.right, extend: true) } else { super.moveRightAndModifySelection(sender) } }
    override func moveUpAndModifySelection(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.up, extend: true) } else { super.moveUpAndModifySelection(sender) } }
    override func moveDownAndModifySelection(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.down, extend: true) } else { super.moveDownAndModifySelection(sender) } }
    override func moveToBeginningOfLine(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.lineStart, extend: false) } else { super.moveToBeginningOfLine(sender) } }
    override func moveToEndOfLine(_ sender: Any?) { if let o = owner, o.hasExtraCarets { o.multiMove(.lineEnd, extend: false) } else { super.moveToEndOfLine(sender) } }

    override func insertNewline(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiNewline(); return }
        if let o = owner, o.completion.isVisible, o.completion.acceptSelected() { return }
        if let o = owner, o.handleNewline() { return }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if let o = owner, o.hasExtraCarets { o.multiTab(); return }
        if let o = owner, o.handleTab(outdent: false) { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if let o = owner, o.handleTab(outdent: true) { return }
        super.insertBacktab(sender)
    }

    override func resignFirstResponder() -> Bool {
        owner?.completion.dismiss()
        owner?.signature.dismiss()
        owner?.hover.hide()
        if owner?.vim != nil { needsDisplay = true }
        return super.resignFirstResponder()
    }

    override func becomeFirstResponder() -> Bool {
        if owner?.vim != nil { needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func didChangeText() {
        super.didChangeText()
        owner?.textDidChangeByEditing()
    }

    override func setSelectedRange(_ charRange: NSRange, affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
    }

    // MARK: Drawing

    func currentLineRect() -> NSRect? {
        guard let lm = layoutManager, let ts = textStorage else { return nil }
        let sel = selectedRange()
        guard sel.length == 0 else { return nil }
        let len = ts.length
        var r: NSRect
        if len == 0 {
            r = lm.extraLineFragmentRect
        } else if sel.location >= len {
            let lastNL = ts.mutableString.character(at: len - 1) == 10
            if lastNL { r = lm.extraLineFragmentRect }
            else { r = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: len - 1), effectiveRange: nil) }
        } else {
            r = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: sel.location), effectiveRange: nil)
        }
        guard r.height > 0 else { return nil }
        r.origin.y += textContainerOrigin.y
        r.origin.x = 0
        r.size.width = max(bounds.width, 10000)
        return r
    }

    func selectionMoved() {
        if lastLineRect != .zero { setNeedsDisplay(lastLineRect) }
        if let r = currentLineRect() { lastLineRect = r; setNeedsDisplay(r) } else { lastLineRect = .zero }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawLineTints(in: rect)
        if let o = owner, let r = currentLineRect() {
            o.theme.currentLine.setFill()
            r.intersection(rect).fill()
        }
        owner?.drawExtraSelectionBackgrounds(in: rect)
        if let o = owner, let line = o.executionLine, let r = lineRect(line) {
            UI.Status.info.withAlphaComponent(o.theme.isDark ? 0.35 : 0.22).setFill()
            r.intersection(rect).fill()
        }
    }

    private func drawLineTints(in rect: NSRect) {
        guard let o = owner, !o.lineTints.isEmpty, let lm = layoutManager, let tc = textContainer else { return }
        let glyphs = lm.glyphRange(forBoundingRect: rect.offsetBy(dx: 0, dy: -textContainerOrigin.y), in: tc)
        let shown = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let lines = o.lineTable.line(of: shown.location)..<o.lineTable.line(of: NSMaxRange(shown)) + 1
        for tint in o.lineTints {
            tint.color.setFill()
            for line in tint.lines.clamped(to: lines) where !tint.except.contains(where: { $0.contains(line) }) {
                if let r = lineRect(line) { r.intersection(rect).fill(using: .sourceOver) }
            }
        }
    }

    /// Full-width rect of a zero-based line (nil if out of range).
    func lineRect(_ line: Int) -> NSRect? {
        guard let o = owner, let lm = layoutManager, let tc = textContainer, line >= 0, line < o.lineTable.lineCount else { return nil }
        let start = o.lineTable.lineStart(line)
        let len = (string as NSString).length
        if start >= len {
            let extra = lm.extraLineFragmentRect
            return extra.height > 0 ? NSRect(x: 0, y: extra.minY + textContainerOrigin.y, width: bounds.width, height: extra.height) : nil
        }
        let g = lm.glyphIndexForCharacter(at: start)
        _ = tc
        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        return NSRect(x: 0, y: frag.minY + textContainerOrigin.y, width: bounds.width, height: frag.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        owner?.drawDiagnostics(in: dirtyRect)
        owner?.drawFoldPlaceholders(in: dirtyRect)
        owner?.drawExtraCarets(in: dirtyRect)
        owner?.vim?.drawCaret(in: dirtyRect)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    func offset(at point: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer, let ts = textStorage, ts.length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        var frac: CGFloat = 0
        let g = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &frac)
        let r = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
        guard r.insetBy(dx: -1, dy: -1).contains(p) else { return nil }
        return lm.characterIndexForGlyph(at: g)
    }

    override func mouseDown(with event: NSEvent) {
        if modifiers(event) == .command, let o = owner {
            let pt = convert(event.locationInWindow, from: nil)
            if let off = offset(at: pt) {
                setSelectedRange(NSRange(location: off, length: 0))
                o.completion.dismiss()
                o.delegate?.editor(o, goToDefinitionAt: off)
                return
            }
        }
        owner?.completion.dismiss()
        if let o = owner {
            if o.foldPlaceholderHit(at: convert(event.locationInWindow, from: nil)) { return }
            if modifiers(event) == .option {
                let before = o.beginOptionMouse()
                super.mouseDown(with: event)
                o.endOptionMouse(before: before)
                return
            }
            o.clearExtraCarets()
        }
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let o = owner else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if modifiers(event) == .command {
            updateLink(at: pt)
            o.hover.mouseMovedAway()
            return
        }
        clearLink()
        o.hover.mouseMoved(to: pt, in: self, offset: offset(at: pt))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearLink()
        owner?.hover.mouseMovedAway()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if modifiers(event) != .command { clearLink() }
    }

    private func updateLink(at pt: NSPoint) {
        guard let lm = layoutManager, let ts = textStorage else { return }
        guard let off = offset(at: pt), let r = owner?.identifierRange(at: off), r.length > 0 else { clearLink(); return }
        if r == linkRange { return }
        clearLink()
        linkRange = r
        lm.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: owner?.theme.colors[.link] ?? NSColor.linkColor],
                                  forCharacterRange: NSIntersectionRange(r, NSRange(location: 0, length: ts.length)))
        NSCursor.pointingHand.set()
    }

    private func clearLink() {
        guard let r = linkRange, let lm = layoutManager, let ts = textStorage else { return }
        let c = NSIntersectionRange(r, NSRange(location: 0, length: ts.length))
        lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: c)
        lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: c)
        linkRange = nil
        NSCursor.iBeam.set()
    }
}

// MARK: Diagnostics squiggles

extension CodeEditorView {
    func drawDiagnostics(in dirty: NSRect) {
        guard !diagItems.isEmpty, let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer else { return }
        let origin = editorTextView.textContainerOrigin
        let len = storage.length
        // Only what is being drawn: asking where a far diagnostic is lays out the text up to it.
        let shown = lm.characterRange(forGlyphRange: lm.glyphRange(forBoundingRect: dirty.offsetBy(dx: -origin.x, dy: -origin.y), in: tc),
                                      actualGlyphRange: nil)
        for item in diagItems {
            let cr = NSIntersectionRange(item.range, NSRange(location: 0, length: len))
            guard cr.length > 0, NSIntersectionRange(cr, shown).length > 0 else { continue }
            let gr = lm.glyphRange(forCharacterRange: cr, actualCharacterRange: nil)
            let color: NSColor
            switch item.diag.severity {
            case .error: color = theme.errorColor
            case .warning: color = theme.warningColor
            case .information: color = theme.infoColor
            case .hint: color = theme.gutterText
            }
            lm.enumerateEnclosingRects(forGlyphRange: gr, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { rect, _ in
                var r = rect
                r.origin.x += origin.x; r.origin.y += origin.y
                guard r.intersects(dirty) else { return }
                color.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 1
                let y = r.maxY - 1.5
                // Only draw the visible part (a rect can span the whole 1e7-wide container).
                let maxX = min(r.maxX, dirty.maxX, r.minX + 20_000)
                var x = max(r.minX, dirty.minX - 4)
                path.move(to: NSPoint(x: x, y: y))
                var up = true
                while x < maxX {
                    x = min(maxX, x + 2)
                    path.line(to: NSPoint(x: x, y: up ? y - 2 : y))
                    up.toggle()
                }
                path.stroke()
            }
        }
    }
}
