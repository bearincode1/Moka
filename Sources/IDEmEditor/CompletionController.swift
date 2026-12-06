import AppKit
import IDEmCore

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
        icon.font = .systemFont(ofSize: 10, weight: .bold) // font-sweep: allow editor module
        icon.textColor = .white
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 3
        name.font = .monospacedSystemFont(ofSize: 12, weight: .regular) // font-sweep: allow editor module
        name.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11) // font-sweep: allow editor module
        detail.lineBreakMode = .byTruncatingMiddle
        detail.alignment = .right
        for v in [icon, name, detail] { addSubview(v) }
        name.cell?.truncatesLastVisibleLine = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let sel = backgroundStyle == .emphasized
            name.textColor = sel ? .alternateSelectedControlTextColor : .labelColor
            detail.textColor = sel ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        }
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 4, y: 3, width: 16, height: 16)
        let dw = min(160, detail.attributedStringValue.size().width + 4)
        detail.frame = NSRect(x: bounds.width - dw - 6, y: 3, width: dw, height: 16)
        name.frame = NSRect(x: 26, y: 2, width: max(10, bounds.width - 26 - dw - 12), height: 18)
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
        guard grew, editor.language != .plain, shouldAutoTrigger() else { return }
        let rev = editor.revision
        let w = DispatchWorkItem { [weak self] in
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
        d.editor(editor, completionsAt: caret, explicit: explicit) { [weak self] items in
            guard let self, my == self.ticket else { return }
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
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 0, height: 0)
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
        let box = NSVisualEffectView()
        box.material = .popover
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        box.layer?.masksToBounds = true
        sv.frame = box.bounds
        sv.autoresizingMask = [.width, .height]
        box.addSubview(sv)
        p.contentView = box
        panel = p
    }

    private func resize() {
        guard let panel, let win = editor.window else { return }
        let rows = min(shown.count, 10)
        let h = CGFloat(rows) * 22 + 2
        let caretRect = editor.editorTextView.firstRect(forCharacterRange: NSRange(location: min(anchor, editor.storage.length), length: 0), actualRange: nil)
        var origin = NSPoint(x: caretRect.minX - 24, y: caretRect.minY - h - 2)
        let screen = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        if origin.y < screen.minY { origin.y = caretRect.maxY + 2 }
        origin.x = min(max(screen.minX, origin.x), screen.maxX - 440)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: 440, height: h), display: true)
    }

    func dismiss() {
        debounce?.cancel()
        ticket += 1
        if let p = panel, p.isVisible {
            p.parent?.removeChildWindow(p)
            p.orderOut(nil)
        }
        shown = []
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
        var s = item.insertText
        if item.kind == .snippet { s = Self.stripSnippet(s) }
        dismiss()
        inserting = true
        editor.replace(NSRange(location: start, length: max(0, end - start)), with: s,
                       selection: NSRange(location: start + (s as NSString).length, length: 0))
        inserting = false
        lastLen = editor.storage.length
        return true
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

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? CompletionCell) ?? {
            let c = CompletionCell(frame: NSRect(x: 0, y: 0, width: 440, height: 22)); c.identifier = id; return c
        }()
        let item = shown[row]
        let (letter, color) = Self.icon(item.kind)
        cell.icon.stringValue = letter
        cell.icon.layer?.backgroundColor = color.cgColor
        cell.name.stringValue = item.label
        cell.detail.stringValue = item.detail ?? ""
        cell.needsLayout = true
        return cell
    }

    static func icon(_ k: CompletionKind) -> (String, NSColor) {
        switch k {
        case .method: return ("m", NSColor(srgbRed: 0.55, green: 0.40, blue: 0.80, alpha: 1))
        case .function: return ("f", NSColor(srgbRed: 0.85, green: 0.62, blue: 0.20, alpha: 1))
        case .constructor: return ("c", NSColor(srgbRed: 0.35, green: 0.62, blue: 0.40, alpha: 1))
        case .field: return ("f", NSColor(srgbRed: 0.35, green: 0.55, blue: 0.80, alpha: 1))
        case .property: return ("p", NSColor(srgbRed: 0.35, green: 0.55, blue: 0.80, alpha: 1))
        case .variable: return ("v", NSColor(srgbRed: 0.60, green: 0.46, blue: 0.67, alpha: 1))
        case .class: return ("C", NSColor(srgbRed: 0.30, green: 0.60, blue: 0.75, alpha: 1))
        case .interface: return ("I", NSColor(srgbRed: 0.40, green: 0.65, blue: 0.45, alpha: 1))
        case .module: return ("M", NSColor(srgbRed: 0.55, green: 0.55, blue: 0.60, alpha: 1))
        case .keyword: return ("k", NSColor(srgbRed: 0.80, green: 0.47, blue: 0.20, alpha: 1))
        case .snippet: return ("s", NSColor(srgbRed: 0.60, green: 0.60, blue: 0.30, alpha: 1))
        case .constant: return ("c", NSColor(srgbRed: 0.60, green: 0.46, blue: 0.67, alpha: 1))
        case .file: return ("F", NSColor(srgbRed: 0.50, green: 0.50, blue: 0.50, alpha: 1))
        case .text: return ("t", NSColor(srgbRed: 0.50, green: 0.50, blue: 0.50, alpha: 1))
        case .other: return ("•", NSColor(srgbRed: 0.50, green: 0.50, blue: 0.50, alpha: 1))
        }
    }
}
