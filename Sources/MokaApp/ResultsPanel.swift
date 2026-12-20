import AppKit
import MokaCore

/// One line of a find-in-project / find-usages result.
struct ResultLine {
    var path: String
    var line: Int      // zero-based
    var column: Int    // zero-based utf16
    var length: Int
    var text: String
}

/// Bottom "Find" tool window: query field (for find in project) + grouped results.
@MainActor
final class ResultsPanel: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    var onOpen: ((String, Int, Int, Int) -> Void)?
    var onClose: (() -> Void)?
    var onSearch: ((String, Bool, Bool) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let search = ChromeSearchField()
    private let caseBox = FlatToggleButton(title: "Aa", target: nil, action: nil)
    private let regexBox = FlatToggleButton(title: ".*", target: nil, action: nil)
    private let outline = NSOutlineView()
    private var root = ""
    private var groups: [(path: String, lines: [ResultLine])] = []
    private final class Group: NSObject { let index: Int; init(_ i: Int) { index = i } }
    private final class Line: NSObject { let g: Int; let i: Int; init(_ g: Int, _ i: Int) { self.g = g; self.i = i } }
    private var groupObjs: [Group] = []
    private var lineObjs: [[Line]] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        titleLabel.font = UI.Font.body()
        titleLabel.textColor = UI.dynamic { $0.secondaryText }
        search.placeholderString = "Find in project"
        search.delegate = self
        search.sendsWholeSearchString = true
        search.target = self
        search.action = #selector(doSearch)
        caseBox.controlSize = .small; regexBox.controlSize = .small
        caseBox.toolTip = "Match case"; regexBox.toolTip = "Regular expression"
        let close = ToolbarIconButton(symbol: "xmark", tip: "Close", target: self, action: #selector(closeTapped))
        close.isHidden = true   // the tool window header has the hide button

        let col = NSTableColumn(identifier: .init("c"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.rowHeight = 30   // the file tree's row height
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 14
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let sep = NSBox(); sep.boxType = .separator

        for v in [titleLabel, search, caseBox, regexBox, close, scroll, sep] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            search.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 4),
            search.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 10),
            search.widthAnchor.constraint(equalToConstant: 320),
            caseBox.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 8),
            caseBox.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            regexBox.leadingAnchor.constraint(equalTo: caseBox.trailingAnchor, constant: 6),
            regexBox.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            close.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func prepareFind(root: String, query: String) {
        self.root = root
        titleLabel.stringValue = "FIND"
        search.isHidden = false; caseBox.isHidden = false; regexBox.isHidden = false
        if !query.isEmpty { search.stringValue = query }
        window?.makeFirstResponder(search)
        if !query.isEmpty { doSearch() }
    }

    func show(title: String, root: String, results: [ResultLine]) {
        self.root = root
        titleLabel.stringValue = title
        search.isHidden = true; caseBox.isHidden = true; regexBox.isHidden = true
        set(results: results)
    }

    func set(results: [ResultLine], status: String? = nil) {
        var order: [String] = []
        var map: [String: [ResultLine]] = [:]
        for r in results {
            if map[r.path] == nil { order.append(r.path) }
            map[r.path, default: []].append(r)
        }
        groups = order.map { ($0, map[$0]!) }
        groupObjs = groups.indices.map { Group($0) }
        lineObjs = groups.indices.map { g in groups[g].lines.indices.map { Line(g, $0) } }
        if let status { titleLabel.stringValue = status }
        else if search.isHidden == false { titleLabel.stringValue = "FIND · \(results.count) in \(groups.count) files" }
        outline.reloadData()
        if groups.count <= 30 { outline.expandItem(nil, expandChildren: true) }
    }

    @objc private func doSearch() {
        let q = search.stringValue
        guard !q.isEmpty else { return }
        titleLabel.stringValue = "SEARCHING…"
        onSearch?(q, caseBox.state == .on, regexBox.state == .on)
    }

    @objc private func closeTapped() { onClose?() }

    @objc private func clicked() {
        guard let l = outline.item(atRow: outline.clickedRow) as? Line else { return }
        let r = groups[l.g].lines[l.i]
        onOpen?(r.path, r.line, r.column, r.length)
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return groupObjs.count }
        if let g = item as? Group { return lineObjs[g.index].count }
        return 0
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let g = item as? Group { return lineObjs[g.index][index] }
        return groupObjs[index]
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Group }
    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }

    /// Background of the matched text in a result line.
    static func matchHighlight(_ t: ChromeTheme) -> NSColor { t.wash.withAlphaComponent(0.55) }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let tf = NSTextField(labelWithString: "")
        tf.lineBreakMode = .byTruncatingTail
        if let g = item as? Group {
            let p = groups[g.index].path
            let rel = p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : p
            // Folio: the file name in ink, its folder and the match count in quiet mono.
            let s = NSMutableAttributedString(string: (rel as NSString).lastPathComponent,
                                              attributes: [.font: UI.Font.ui(UI.Font.base, .medium), .foregroundColor: UI.dynamic { $0.text }])
            let folder = (rel as NSString).deletingLastPathComponent
            s.append(NSAttributedString(string: "   \(folder.isEmpty ? "" : folder + "   ")\(groups[g.index].lines.count)",
                                        attributes: [.font: UI.Font.monoUI(11), .foregroundColor: UI.dynamic { $0.mutedText }]))
            tf.attributedStringValue = s
        } else if let l = item as? Line {
            let r = groups[l.g].lines[l.i]
            let trimmed = r.text.trimmingCharacters(in: .whitespaces)
            let lead = (r.text as NSString).length - (trimmed as NSString).length
            let s = NSMutableAttributedString(string: "\(r.line + 1)   ", attributes: [
                .font: UI.Font.monoUI(11), .foregroundColor: UI.dynamic { $0.mutedText }])
            let body = NSMutableAttributedString(string: String(trimmed.prefix(300)),
                                                 attributes: [.font: UI.Font.monoUI(12), .foregroundColor: UI.dynamic { $0.text }])
            let hl = NSRange(location: r.column - lead, length: r.length)
            if hl.location >= 0, NSMaxRange(hl) <= body.length {
                body.addAttributes([.backgroundColor: Self.matchHighlight(ChromeTheme.current(for: o))], range: hl)
            }
            s.append(body)
            tf.attributedStringValue = s
        }
        return tf
    }
}

/// Find in project: ripgrep if available, otherwise a Swift fallback scan.
enum ProjectSearch {
    static func run(query: String, root: String, caseSensitive: Bool, regex: Bool, excluded: [String]) async -> [ResultLine] {
        if Shell.which("rg") != nil {
            var args = ["--json", "--max-count", "200", "--max-filesize", "2M", "--max-columns", "400"]
            if !caseSensitive { args.append("-i") }
            if !regex { args.append("-F") }
            for e in excluded { args += ["-g", "!\(e)"] }
            args += ["-e", query, "."]
            guard let r = try? await Shell.run("rg", args, cwd: root) else { return [] }
            return parseRipgrep(r.stdout, root: root)
        }
        return await Task.detached { fallback(query: query, root: root, caseSensitive: caseSensitive, regex: regex, excluded: Set(excluded)) }.value
    }

    private static func parseRipgrep(_ out: String, root: String) -> [ResultLine] {
        var results: [ResultLine] = []
        for line in out.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "match",
                  let d = obj["data"] as? [String: Any],
                  let pathText = (d["path"] as? [String: Any])?["text"] as? String,
                  let lineText = (d["lines"] as? [String: Any])?["text"] as? String,
                  let lineNo = d["line_number"] as? Int else { continue }
            let path = pathText.hasPrefix("./") ? root + "/" + pathText.dropFirst(2) : (pathText.hasPrefix("/") ? pathText : root + "/" + pathText)
            let text = lineText.trimmingCharacters(in: .newlines)
            let bytes = Array(text.utf8)
            for sm in (d["submatches"] as? [[String: Any]]) ?? [] {
                let s = sm["start"] as? Int ?? 0, e = sm["end"] as? Int ?? 0
                let prefix = String(decoding: bytes.prefix(min(s, bytes.count)), as: UTF8.self)
                let match = String(decoding: bytes[min(s, bytes.count)..<min(e, bytes.count)], as: UTF8.self)
                results.append(ResultLine(path: path, line: lineNo - 1, column: (prefix as NSString).length,
                                          length: (match as NSString).length, text: text))
                if results.count >= 5000 { return results }
            }
        }
        return results
    }

    private static func fallback(query: String, root: String, caseSensitive: Bool, regex: Bool, excluded: Set<String>) -> [ResultLine] {
        var results: [ResultLine] = []
        let opts: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        let re = regex ? try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : [.caseInsensitive]) : nil
        guard let en = FileManager.default.enumerator(atPath: root) else { return [] }
        while let rel = en.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if excluded.contains(name) || excluded.contains(rel) { en.skipDescendants(); continue }
            let path = root + "/" + rel
            guard let attrs = en.fileAttributes, attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? Int ?? 0) < 2_000_000,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for (i, l) in text.components(separatedBy: "\n").enumerated() {
                let ns = l as NSString
                if let re {
                    for m in re.matches(in: l, range: NSRange(location: 0, length: ns.length)) {
                        results.append(ResultLine(path: path, line: i, column: m.range.location, length: m.range.length, text: l))
                    }
                } else {
                    var r = ns.range(of: query, options: opts)
                    while r.location != NSNotFound {
                        results.append(ResultLine(path: path, line: i, column: r.location, length: r.length, text: l))
                        let start = NSMaxRange(r)
                        r = ns.range(of: query, options: opts, range: NSRange(location: start, length: ns.length - start))
                    }
                }
                if results.count >= 5000 { return results }
            }
        }
        return results
    }
}
