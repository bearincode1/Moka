import AppKit
import MokaCore

private final class CompletionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CompletionCell: NSTableCellView {
    let icon = NSTextField(labelWithString: "")
    let name = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.alignment = .center
        icon.font = UI.Font.ui(10, .bold)
        icon.wantsLayer = true
        icon.layer?.cornerRadius = UI.Radius.small
        name.font = UI.Font.monoUI(12)
        name.textColor = UI.dynamic { $0.text }
        name.lineBreakMode = .byTruncatingTail
        detail.font = UI.Font.ui(11)
        detail.textColor = UI.dynamic { $0.secondaryText }
        detail.lineBreakMode = .byTruncatingMiddle
        detail.alignment = .right
        for v in [icon, name, detail] { addSubview(v) }
        name.cell?.truncatesLastVisibleLine = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 10, y: 4, width: 16, height: 16)
        let dw = min(160, detail.attributedStringValue.size().width + 4)
        detail.frame = NSRect(x: bounds.width - dw - 12, y: 4, width: dw, height: 16)
        name.frame = NSRect(x: 34, y: 3, width: max(10, bounds.width - 34 - dw - 18), height: 18)
    }
}

final class CompletionController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    unowned let editor: CodeEditorView
    private var panel: CompletionPanel?
    private let table = NSTableView()
    private var all: [CompletionItem] = []
    private var shown: [CompletionItem] = []
    private var anchor = 0
    private var debounce: DispatchWorkItem?
    /// Where the word starts that a list has been asked for, until it comes.
    private var asked: Int?
    private var inserting = false
    private var lastLen = 0
    private var ticket = 0

    init(editor: CodeEditorView) { self.editor = editor }

    var isVisible: Bool { panel?.isVisible == true }

    // MARK: Triggering

    private var text: NSString { editor.ns }

    private func isIdent(_ c: UInt16) -> Bool {
        if (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 128 { return true }
        if editor.language == .php || editor.language == .blade { return c == 36 || c == 92 }
        return false
    }

    private func prefixStart(_ caret: Int) -> Int {
        var s = caret
        let t = text
        while s > 0, isIdent(t.character(at: s - 1)) { s -= 1 }
        return s
    }

    func textChanged() {
        if inserting || !editor.extraSelections.isEmpty { return }
        let len = editor.storage.length
        let grew = len > lastLen
        lastLen = len
        if isVisible {
            if let typed = validTyped() {
                filter(typed)
                if shown.isEmpty { dismiss() } else { return }
            } else { dismiss() }
        }
        debounce?.cancel()
        debounce = nil
        // Without the focus the text was changed from elsewhere (Replace in Project).
        guard grew, editor.isFocused, editor.language != .plain, shouldAutoTrigger() else { return }
        let rev = editor.revision
        let w = DispatchWorkItem { [weak self] in
            self?.debounce = nil
            guard let self, self.editor.revision == rev else { return }
            self.request(explicit: false)
        }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func shouldAutoTrigger() -> Bool {
        let sel = editor.editorTextView.selectedRange()
        guard sel.length == 0, sel.location > 0 else { return false }
        let t = text
        let caret = sel.location
        let last = t.character(at: caret - 1)
        let prev: UInt16 = caret > 1 ? t.character(at: caret - 2) : 0
        let lang = editor.language
        let phpLike = lang == .php || lang == .blade
        if phpLike {
            if last == 62 && prev == 45 { return true }          // ->
            if last == 58 && prev == 58 { return true }          // ::
            if last == 36 { return true }                         // $
        }
        if last == 46 && (lang == .javascript || lang == .typescript || lang == .python) { return true }
        let ps = prefixStart(caret)
        let n = caret - ps
        if n >= 2 {
            // not purely digits
            let c0 = t.character(at: ps)
            if c0 >= 48 && c0 <= 57 { return false }
            return true
        }
        return false
    }

    func request(explicit: Bool) {
        guard let d = editor.delegate else { return }
        let caret = editor.editorTextView.selectedRange().location
        ticket += 1
        let my = ticket
        let startAnchor = prefixStart(caret)
        asked = startAnchor
        d.editor(editor, completionsAt: caret, explicit: explicit) { [weak self] items in
            guard let self, my == self.ticket else { return }
            self.asked = nil
            if items.isEmpty { if explicit { self.dismiss() }; return }
            self.all = items
            self.anchor = startAnchor
            if let r = items.first?.replaceRange {
                let s = self.editor.lineTable.offset(line: r.start.line, character: r.start.character)
                if s <= caret { self.anchor = s }
            }
            guard let typed = self.validTyped() else { return }
            self.filter(typed)
            if self.shown.isEmpty { self.dismiss() } else { self.present() }
        }
    }

    /// A list is open, or is coming for the word at the caret.
    private var isListWanted: Bool {
        isVisible || debounce != nil || (asked != nil && asked == prefixStart(editor.editorTextView.selectedRange().location))
    }

    private func validTyped() -> String? {
        let caret = editor.editorTextView.selectedRange().location
        guard editor.editorTextView.selectedRange().length == 0, caret >= anchor, caret <= text.length else { return nil }
        let r = NSRange(location: anchor, length: caret - anchor)
        let t = text
        var k = r.location
        while k < NSMaxRange(r) { if !isIdent(t.character(at: k)) { return nil }; k += 1 }
        return t.substring(with: r)
    }

    func selectionChanged() {
        guard isVisible, !inserting else { return }
        if validTyped() == nil { dismiss() }
    }

    // MARK: Filtering

    private func filter(_ typed: String) {
        if typed.isEmpty {
            shown = Array(all.sorted { ($0.sortText ?? $0.label) < ($1.sortText ?? $1.label) }.prefix(300))
        } else {
            let q = Array(typed.lowercased().utf16)
            var scored: [(Int, CompletionItem)] = []
            for item in all {
                let l = Array(item.label.lowercased().utf16)
                if let s = score(l, q) { scored.append((s, item)) }
            }
            scored.sort {
                if $0.0 != $1.0 { return $0.0 < $1.0 }
                return ($0.1.sortText ?? $0.1.label) < ($1.1.sortText ?? $1.1.label)
            }
            shown = scored.prefix(300).map { $0.1 }
        }
        if panel != nil { table.reloadData(); if !shown.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }; resize() }
    }

    private func score(_ label: [UInt16], _ q: [UInt16]) -> Int? {
        if q.count > label.count { return nil }
        if label.starts(with: q) { return label.count - q.count }
        var qi = 0, gaps = 0, lastMatch = -1
        for (i, c) in label.enumerated() where qi < q.count && c == q[qi] {
            if lastMatch >= 0 { gaps += i - lastMatch - 1 } else { gaps += i }
            lastMatch = i; qi += 1
        }
        return qi == q.count ? 1000 + gaps * 2 + label.count : nil
    }

    // MARK: Panel

    /// Room above the first row and under the last.
    private static let padding: CGFloat = 5

    private func present() {
        guard let win = editor.window else { return }
        if panel == nil { buildPanel() }
        guard let panel else { return }
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.scrollRowToVisible(0)
        resize()
        if panel.parent == nil { win.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func buildPanel() {
        let p = CompletionPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.hasShadow = true
        p.backgroundColor = .clear
        p.level = .floating
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = UI.Control.row
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.style = .plain
        table.backgroundColor = .clear
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.allowsEmptySelection = false
        let sv = NSScrollView()
        sv.documentView = table
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsets(top: Self.padding, left: 0, bottom: Self.padding, right: 0)
        p.contentView = FloatingCard(content: sv)
        panel = p
    }

    private func resize() {
        guard let panel, let win = editor.window else { return }
        let rows = min(shown.count, 10)
        let h = CGFloat(rows) * table.rowHeight + Self.padding * 2
        let caretRect = editor.editorTextView.firstRect(forCharacterRange: NSRange(location: min(anchor, editor.storage.length), length: 0), actualRange: nil)
        var origin = NSPoint(x: caretRect.minX - 24, y: caretRect.minY - h - 2)
        let screen = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        if origin.y < screen.minY { origin.y = caretRect.maxY + 2 + editor.signature.height }
        origin.x = min(max(screen.minX, origin.x), screen.maxX - 440)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: 440, height: h), display: true)
    }

    func dismiss() {
        debounce?.cancel()
        debounce = nil
        asked = nil
        ticket += 1
        if let p = panel, p.isVisible {
            p.parent?.removeChildWindow(p)
            p.orderOut(nil)
        }
        shown = []
        table.reloadData()   // a list closed before it was drawn still asks for its rows
    }

    // MARK: Keys / accept

    func handleKey(_ event: NSEvent) -> Bool {
        guard isVisible else { return false }
        let m = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard m.isEmpty else { return false }
        switch event.keyCode {
        case 125: move(1); return true
        case 126: move(-1); return true
        case 36, 76, 48: return acceptSelected()
        case 53: dismiss(); return true
        default: return false
        }
    }

    private func move(_ d: Int) {
        guard !shown.isEmpty else { return }
        let r = min(max(0, table.selectedRow + d), shown.count - 1)
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    @objc private func doubleClicked() { _ = acceptSelected() }

    @discardableResult
    func acceptSelected() -> Bool {
        let row = table.selectedRow
        guard isVisible, row >= 0, row < shown.count else { return false }
        let item = shown[row]
        let caret = editor.editorTextView.selectedRange().location
        var start = anchor, end = caret
        if let r = item.replaceRange {
            start = min(editor.lineTable.offset(line: r.start.line, character: r.start.character), caret)
            end = max(caret, editor.lineTable.offset(line: r.end.line, character: r.end.character))
        }
        dismiss()
        accept(item, replacing: NSRange(location: start, length: max(0, end - start)))
        return true
    }

    /// Writes the suggestion over `range` and, elsewhere in the file, what comes with it (the import of a class).
    func accept(_ item: CompletionItem, replacing range: NSRange) {
        var s = item.insertText
        if item.kind == .snippet { s = Self.stripSnippet(s) }
        let written = item.resolveID == nil ? nil : text.substring(to: range.location) + s
        // Each edit is given for the text as it was, so they go in from the bottom up.
        let extra = item.additionalEdits.map { (nsRange($0.range), $0.newText) }.filter { NSIntersectionRange($0.0, range).length == 0 }
        // The word last: an import that goes right where it starts is written before it, not under it.
        apply(extra + [(range, s)], caret: { edits in
            NSRange(location: range.location + (s as NSString).length + Self.shift(edits.dropLast(), before: range.location), length: 0)
        })
        guard let written, let delegate = editor.delegate else { return }
        delegate.editor(editor, resolve: item) { [weak self] whole in
            // It was worked out for the text above the suggestion: only written if that is still the same, and the
            // suggestion has not been taken back.
            let length = (written as NSString).length
            guard let self, self.text.length >= length, self.text.substring(to: length) == written else { return }
            let late = whole.additionalEdits.map { (self.nsRange($0.range), $0.newText) }.filter { NSMaxRange($0.0) <= range.location }
            guard !late.isEmpty else { return }
            let selection = self.editor.editorTextView.selectedRange()
            let others = self.editor.extraSelections, wanted = self.isListWanted
            func moved(_ r: NSRange) -> NSRange { NSRange(location: r.location + Self.shift(late[...], before: r.location), length: r.length) }
            self.editor.applyingMulti = true   // an edit takes the other carets away
            self.apply(late, caret: { _ in moved(selection) })
            self.editor.applyingMulti = false
            if !others.isEmpty { self.editor.commitSelections(others.map(moved) + [moved(selection)], primary: others.count) }
            if wanted {   // the list open or on its way is for places that have moved
                self.dismiss()
                self.request(explicit: false)
            }
        }
    }

    private func nsRange(_ r: MokaCore.TextRange) -> NSRange {
        let from = editor.lineTable.offset(line: r.start.line, character: r.start.character)
        return NSRange(location: from, length: max(0, editor.lineTable.offset(line: r.end.line, character: r.end.character) - from))
    }

    private func apply(_ edits: [(NSRange, String)], caret: ([(NSRange, String)]) -> NSRange) {
        let undo = editor.editorTextView.undoManager
        inserting = true
        undo?.beginUndoGrouping()
        // Two at one place keep the order they were given in.
        for (range, s) in edits.enumerated().sorted(by: { ($0.element.0.location, $0.offset) > ($1.element.0.location, $1.offset) }).map(\.element) {
            editor.replace(range, with: s)
        }
        undo?.endUndoGrouping()
        editor.editorTextView.setSelectedRange(caret(edits))
        inserting = false
        lastLen = editor.storage.length
    }

    /// How far the edits that end before `offset` move it.
    private static func shift(_ edits: ArraySlice<(NSRange, String)>, before offset: Int) -> Int {
        edits.filter { NSMaxRange($0.0) <= offset }.reduce(0) { $0 + ($1.1 as NSString).length - $1.0.length }
    }

    static func stripSnippet(_ s: String) -> String {
        guard s.contains("$") else { return s }
        var out = ""
        let u = Array(s)
        var i = 0
        while i < u.count {
            if u[i] == "$", i + 1 < u.count {
                if u[i + 1] == "{", let close = u[i...].firstIndex(of: "}") {
                    let inner = String(u[(i + 2)..<close])
                    if let colon = inner.firstIndex(of: ":") { out += inner[inner.index(after: colon)...] }
                    i = close + 1; continue
                }
                if u[i + 1].isNumber { i += 2; continue }
            }
            out.append(u[i]); i += 1
        }
        return out
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = FlatRowView()
        v.isAlwaysFocused = true
        return v
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? CompletionCell) ?? {
            let c = CompletionCell(frame: NSRect(x: 0, y: 0, width: 440, height: UI.Control.row)); c.identifier = id; return c
        }()
        let item = shown[row]
        let (letter, color) = Self.icon(item.kind)
        cell.icon.stringValue = letter
        // The kind's ink on a wash of itself, so the letter reads in light and dark themes alike.
        cell.icon.textColor = color
        tableView.effectiveAppearance.performAsCurrentDrawingAppearance {
            cell.icon.layer?.backgroundColor = color.withAlphaComponent(0.18).cgColor
        }
        cell.name.stringValue = item.label
        cell.detail.stringValue = item.detail ?? ""
        cell.needsLayout = true
        return cell
    }

    static func icon(_ k: CompletionKind) -> (String, NSColor) {
        switch k {
        case .method: return ("m", UI.dynamic { $0.plum })
        case .function: return ("f", UI.dynamic { $0.marigold })
        case .constructor: return ("c", UI.dynamic { $0.meadow })
        case .field: return ("f", UI.dynamic { $0.lagoon })
        case .property: return ("p", UI.dynamic { $0.lagoon })
        case .variable: return ("v", UI.dynamic { $0.plum })
        case .class: return ("C", UI.dynamic { $0.lagoon })
        case .interface: return ("I", UI.dynamic { $0.meadow })
        case .module: return ("M", UI.dynamic { $0.secondaryText })
        case .keyword: return ("k", UI.dynamic { $0.tangerine })
        case .snippet: return ("s", UI.dynamic { $0.marigold })
        case .constant: return ("c", UI.dynamic { $0.plum })
        case .file: return ("F", UI.dynamic { $0.secondaryText })
        case .text: return ("t", UI.dynamic { $0.secondaryText })
        case .other: return ("•", UI.dynamic { $0.secondaryText })
        }
    }
}
