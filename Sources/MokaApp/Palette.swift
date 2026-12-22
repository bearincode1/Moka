import AppKit
import MokaCore

struct PaletteItem {
    var title: String
    var subtitle: String
    var icon: String          // SF symbol
    var action: @MainActor () -> Void
}

/// Fuzzy scoring: subsequence match with bonuses for word starts, consecutive runs and basename hits.
enum Fuzzy {
    static func score(_ query: String, _ candidate: String) -> Int? {
        if query.isEmpty { return 0 }
        let q = Array(query.lowercased().utf16)
        let c = Array(candidate.utf16)
        let cl = Array(candidate.lowercased().utf16)
        var qi = 0, score = 0, run = 0, last = -2
        for i in 0..<cl.count where qi < q.count {
            if cl[i] == q[qi] {
                var s = 1
                let prev: UInt16 = i > 0 ? c[i - 1] : 47
                if prev == 47 || prev == 95 || prev == 45 || prev == 46 || prev == 92 || prev == 32 { s += 8 }   // / _ - . \ space
                else if c[i] >= 65 && c[i] <= 90 && !(prev >= 65 && prev <= 90) { s += 6 }                     // camel hump
                if last == i - 1 { run += 1; s += 4 * run } else { run = 0 }
                score += s
                last = i
                qi += 1
            }
        }
        guard qi == q.count else { return nil }
        return score * 100 / max(10, c.count / 2 + 10)
    }

    /// One query against many file paths. The same scores as `score`, without building an array and a lowercased copy
    /// of every path; a path with other than ASCII letters goes through `score`.
    struct Query {
        let text: String
        private let lower: [UInt8]
        private let isASCII: Bool
        private let hasSlash: Bool

        init(_ text: String) {
            self.text = text
            lower = Array(text.lowercased().utf8)
            isASCII = lower.allSatisfy { $0 < 128 }
            hasSlash = text.contains("/")
        }

        /// The file's name counts three times its path, and a name that starts with the query goes first.
        func scoreFile(_ path: String) -> Int? {
            if isASCII, !lower.isEmpty {
                var path = path
                let fast: Int?? = path.withUTF8 { bytes in
                    guard bytes.allSatisfy({ $0 < 128 }) else { return Int??.none }
                    let slash = bytes.lastIndex(of: 47).map { $0 + 1 } ?? 0
                    let name = UnsafeBufferPointer(rebasing: bytes[slash...])
                    return .some(combine(name: score(name), startsName: startsWithQuery(name)) { score(bytes) })
                }
                if let fast { return fast }
            }
            let name = (path as NSString).lastPathComponent
            return combine(name: Fuzzy.score(text, name), startsName: name.lowercased().hasPrefix(text.lowercased())) {
                Fuzzy.score(text, path)
            }
        }

        private func combine(name: Int?, startsName: Bool, path: () -> Int?) -> Int? {
            var best = name.map { $0 * 3 + (startsName ? 500 : 0) }
            if hasSlash || best == nil, let s = path() { best = max(best ?? 0, s) }
            return best
        }

        private func startsWithQuery(_ c: UnsafeBufferPointer<UInt8>) -> Bool {
            c.count >= lower.count && lower.indices.allSatisfy { Self.lowered(c[$0]) == lower[$0] }
        }

        private static func lowered(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }

        private func score(_ c: UnsafeBufferPointer<UInt8>) -> Int? {
            var qi = 0, score = 0, run = 0, last = -2
            for i in 0..<c.count {
                guard qi < lower.count else { break }
                guard Self.lowered(c[i]) == lower[qi] else { continue }
                var s = 1
                let prev: UInt8 = i > 0 ? c[i - 1] : 47
                if prev == 47 || prev == 95 || prev == 45 || prev == 46 || prev == 92 || prev == 32 { s += 8 }
                else if c[i] >= 65 && c[i] <= 90 && !(prev >= 65 && prev <= 90) { s += 6 }
                if last == i - 1 { run += 1; s += 4 * run } else { run = 0 }
                score += s
                last = i
                qi += 1
            }
            return qi == lower.count ? score * 100 / max(10, c.count / 2 + 10) : nil
        }
    }
}

/// Floating command palette (Go to File / Class / Symbol / Search Everywhere / File Structure).
@MainActor
final class PaletteController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    let panel: NSPanel
    let field = NSTextField()
    let table = NSTableView()
    let effect = PaletteBackdropView()
    let roastBackdrop = ThemedView()
    var roastObserver: RoastAppearanceObserver?
    let hint = NSTextField(labelWithString: "")
    var items: [PaletteItem] = []
    private var provider: ((String) async -> [PaletteItem])?
    private var searchTask: Task<Void, Never>?

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                        styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.delegate = self
        panel.isReleasedWhenClosed = false

        effect.material = .popover
        effect.state = .active
        panel.contentView = effect

        field.placeholderString = "Search"
        field.font = UI.Font.ui(17)
        field.focusRingType = .none
        field.isBordered = false
        field.drawsBackground = false
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        hint.font = UI.Font.monoUI(10.5, .semibold)
        hint.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 44
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(activate)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let sep = ThemedView(); sep.fill = { $0.hairline }; sep.translatesAutoresizingMaskIntoConstraints = false

        roastBackdrop.translatesAutoresizingMaskIntoConstraints = false
        roastBackdrop.isHidden = true
        effect.addSubview(roastBackdrop)
        effect.addSubview(field); effect.addSubview(hint); effect.addSubview(sep); effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            roastBackdrop.topAnchor.constraint(equalTo: effect.topAnchor), roastBackdrop.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            roastBackdrop.leadingAnchor.constraint(equalTo: effect.leadingAnchor), roastBackdrop.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hint.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 20),
            field.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 6),
            field.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            field.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            sep.heightAnchor.constraint(equalToConstant: 1),
            sep.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            sep.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        effect.onAppearanceChange = { [weak self] in self?.roastObserver?.appearanceChanged() }
        refreshRoast()
    }

    func show(over window: NSWindow?, title: String, placeholder: String, initialQuery: String = "",
              provider: @escaping (String) async -> [PaletteItem]) {
        self.provider = provider
        hint.stringValue = title.uppercased()
        field.placeholderString = placeholder
        field.stringValue = initialQuery
        items = []
        refreshRoast()
        table.reloadData()
        if let window {
            let f = window.frame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 90))
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        runSearch()
    }

    /// Shows a fixed list (e.g. multiple definitions).
    func showList(over window: NSWindow?, title: String, items fixed: [PaletteItem]) {
        show(over: window, title: title, placeholder: "Filter") { q in
            q.isEmpty ? fixed : fixed.compactMap { i in Fuzzy.score(q, i.title + " " + i.subtitle).map { (i, $0) } }
                .sorted { $0.1 > $1.1 }.map(\.0)
        }
    }

    func close() { panel.orderOut(nil) }

    private func runSearch() {
        searchTask?.cancel()
        let q = field.stringValue
        guard let provider else { return }
        searchTask = Task { [weak self] in
            let result = await provider(q)
            guard !Task.isCancelled, let self else { return }
            self.items = Array(result.prefix(200))
            self.table.reloadData()
            if !self.items.isEmpty { self.table.selectRowIndexes([0], byExtendingSelection: false); self.table.scrollRowToVisible(0) }
        }
    }

    func controlTextDidChange(_ obj: Notification) { runSearch() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): activate(); return true
        case #selector(NSResponder.cancelOperation(_:)): close(); return true
        default: return false
        }
    }

    private func move(_ d: Int) {
        guard !items.isEmpty else { return }
        let r = max(0, min(items.count - 1, table.selectedRow + d))
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    @objc private func activate() {
        let r = table.selectedRow
        guard r >= 0, r < items.count else { return }
        let item = items[r]
        close()
        item.action()
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PaletteRoastRowView() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<items.count), columnIndexes: [0])
    }

    /// The Folio line icon for a palette item's SF Symbol name, else the symbol itself (both templates).
    static func folioIcon(_ symbol: String) -> NSImage {
        // The palette's own kinds of result; everything else as in the rest of the app.
        let own = ["clock.arrow.circlepath": "refresh", "sparkles": "agents", "mappin": "map", "bolt": "pulse"]
        if let name = own[symbol] ?? FolioIcons.symbolMap[symbol], let img = FolioIcons.image(name, size: 18) { return img }
        return FolioIconButton.glyph(symbol, size: 16) ?? NSImage()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        let v = NSTableCellView()
        let chrome = ChromeTheme.current(for: effect)
        let selected = table.selectedRow == row
        let icon = NSImageView(image: Self.folioIcon(item.icon))
        icon.contentTintColor = selected ? chrome.accent : chrome.secondaryText
        let title = NSTextField(labelWithString: item.title)
        title.font = UI.Font.ui(14, .medium)
        title.textColor = chrome.text
        title.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: item.subtitle)
        sub.font = UI.Font.monoUI(11)
        sub.textColor = chrome.secondaryText
        sub.lineBreakMode = .byTruncatingHead
        for x in [icon, title, sub] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            title.topAnchor.constraint(equalTo: v.topAnchor, constant: 5),
            title.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -10),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -10),
        ])
        return v
    }
}
