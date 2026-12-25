import AppKit
import MokaCore

/// One line of a find-in-project / find-usages result.
struct ResultLine {
    var path: String
    var line: Int      // zero-based
    var column: Int    // zero-based utf16
    var length: Int
    var text: String
    /// A mark before the text (a problem's severity).
    var mark: NSColor?
}

/// Bottom "Find" tool window: query field (for find in project) + grouped results. Replacing adds a second field: every
/// match then shows what it becomes and has a check box, and only the ticked ones are written.
@MainActor
final class ResultsPanel: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    var onOpen: ((String, Int, Int, Int) -> Void)?
    var onSearch: ((String, Bool, Bool) -> Void)?
    var onReplace: (([ProjectReplace.Change]) -> Void)?
    var onUndoReplace: (([ProjectReplace.Record]) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let search = ChromeSearchField()
    private let caseBox = FolioIconButton(toggle: "Aa", tip: "Match Case", target: nil, action: nil)
    private let regexBox = FolioIconButton(toggle: ".*", tip: "Regular Expression", target: nil, action: nil)
    private let replaceToggle = FolioIconButton(symbol: "arrow.2.squarepath", tip: "Replace (\(MainMenu.shortcut(#selector(ProjectActions.replaceInProject(_:))) ?? "⇧⌘R"))", target: nil, action: nil)
    private let replacement = FieldTextBox(placeholder: "Replace with", height: ChromeSearchField.height, leadingSymbol: "arrow.turn.down.right")
    private lazy var replaceButton = FlatButton(title: "Replace", style: .primary, size: .small, target: self, action: #selector(replaceTicked))
    private lazy var undoButton = FlatButton(title: "Undo", style: .secondary, size: .small, target: self, action: #selector(undoReplace))
    /// What each result becomes, in the shape of `groups`; nil for one that cannot be replaced. Empty when only finding.
    private var newTexts: [[String?]] = []
    private struct Place: Hashable { var g: Int, i: Int }
    private var unticked: Set<Place> = []
    /// The list is still that of the search in the fields: false while searching and once it has been replaced from.
    private var isCurrent = false
    private var undoable: [ProjectReplace.Record] = []
    /// A proposal can be undone also when it wrote in no file.
    private var canUndo = false
    /// Files are being written, with these changes. By the time it ends the user may have gone on to another list.
    private var isWriting = false
    private var sent: [ProjectReplace.Change] = []
    private var isAnotherList = false
    /// Changes worked out elsewhere, to look at before they are made, in place of a search and its replacement.
    struct Proposal {
        /// On its button, and what it says while it works and when it is done.
        var verb: String, doing: String, done: String
        var apply: ([ProjectReplace.Change]) -> Void
        var undo: ([ProjectReplace.Record]) -> Void
    }
    private var proposal: Proposal?
    private var proposed: [[String?]] = []
    private let empty = EmptyState(symbol: "magnifyingglass", title: "")
    /// The search the empty list is about, or nil before the first one.
    private var searched: String?
    private var emptyTitle = "Nothing to show"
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
        for b in [caseBox, regexBox] { b.target = self; b.action = #selector(doSearch) }
        replaceToggle.setButtonType(.pushOnPushOff)
        replaceToggle.target = self
        replaceToggle.action = #selector(replaceToggled)
        replacement.field.font = UI.Font.ui(13)
        replacement.field.delegate = self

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
        let sep = FolioHairline()

        for v in [titleLabel, search, caseBox, regexBox, replaceToggle, replacement, replaceButton, undoButton, scroll, sep] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        empty.center(in: scroll, of: self)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The field gives way when the dock is narrow; the options and the count stay.
        let searchWidth = search.widthAnchor.constraint(equalToConstant: 320)
        searchWidth.priority = .defaultHigh
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        replaceToggle.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12).isActive = true
        NSLayoutConstraint.activate([
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            search.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 4),
            search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            searchWidth,
            caseBox.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 6),
            caseBox.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            regexBox.leadingAnchor.constraint(equalTo: caseBox.trailingAnchor, constant: 2),
            regexBox.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            replaceToggle.leadingAnchor.constraint(equalTo: regexBox.trailingAnchor, constant: 2),
            replaceToggle.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            replacement.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 6),
            replacement.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            replacement.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            undoButton.leadingAnchor.constraint(equalTo: replaceButton.trailingAnchor, constant: 6),
            undoButton.centerYAnchor.constraint(equalTo: replaceButton.centerYAnchor),
            undoButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            besideSearch,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            titleLabel.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            underSearch,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        showsReplacement()
        updateEmpty()
    }
    required init?(coder: NSCoder) { fatalError() }

    private lazy var besideReplacement = [replaceButton.leadingAnchor.constraint(equalTo: replacement.trailingAnchor, constant: 8),
                                          replaceButton.centerYAnchor.constraint(equalTo: replacement.centerYAnchor)]
    private lazy var besideTitle = [replaceButton.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 12),
                                    replaceButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor)]
    private lazy var underSearch = outline.enclosingScrollView!.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 4)
    private lazy var underReplacement = outline.enclosingScrollView!.topAnchor.constraint(equalTo: replacement.bottomAnchor, constant: 6)

    func prepareFind(root: String, query: String, replacing: Bool = false) {
        if search.isHidden { clear() }   // usages or comments: not what the field looks for
        self.root = root
        titleLabel.stringValue = ""
        replaceToggle.state = replacing ? .on : .off
        showsSearch(true)
        if !query.isEmpty { search.stringValue = query }
        outline.reloadData()
        window?.makeFirstResponder(search)
        // The list to replace from has to be whole, and of the files as they are now.
        if !query.isEmpty || replacing || searched == nil { doSearch() }
    }

    private func clear() {
        searched = nil
        undoable = []
        isAnotherList = isWriting
        set(results: [], status: "")
        isCurrent = false
        updateReplaceButton()
    }

    /// The matches are of the worktree that was in front. A list with a title says what it is of, and stays.
    func worktreeChanged(to root: String) {
        guard !search.isHidden, root != self.root else { return }
        clear()
        self.root = root
    }

    /// A list with a title instead of the search field; `empty` is what it says when it has nothing.
    func show(title: String, root: String, results: [ResultLine], empty: String = "Nothing to show") {
        list(title: title, root: root, results: results, empty: empty)
    }

    /// The same with what each line becomes, a box to leave it out, and a button that does it. `title` says of what.
    func propose(_ proposal: Proposal, title: String, root: String, changes: [ProjectReplace.Change]) {
        var texts: [String: [String?]] = [:], order: [String] = []
        for c in changes {
            if texts[c.match.path] == nil { order.append(c.match.path) }
            texts[c.match.path, default: []].append(c.newText)
        }
        undoable = []; canUndo = false
        list(title: title, root: root, results: changes.map(\.match), empty: "Nothing to change", proposal: (proposal, order.map { texts[$0]! }))
    }

    private func list(title: String, root: String, results: [ResultLine], empty: String, proposal: (Proposal, [[String?]])? = nil) {
        self.proposal = proposal?.0
        proposed = proposal?.1 ?? []
        groups = []   // the rows there are do not go with the new texts
        self.root = root
        isAnotherList = isWriting
        titleLabel.stringValue = title
        emptyTitle = empty
        showsSearch(false)
        set(results: results)
    }

    private lazy var besideSearch = titleLabel.leadingAnchor.constraint(equalTo: replaceToggle.trailingAnchor, constant: 12)
    private lazy var alone = titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
    /// Find has its field; usages and problems are a title over their list.
    private func showsSearch(_ on: Bool) {
        if on { proposal = nil; proposed = [] }
        for v in [search, caseBox, regexBox, replaceToggle] as [NSView] { v.isHidden = !on }
        (on ? alone : besideSearch).isActive = false
        (on ? besideSearch : alone).isActive = true
        showsReplacement()
        updateEmpty()
    }

    private func updateEmpty() {
        empty.isHidden = !groups.isEmpty
        if search.isHidden { empty.set(title: emptyTitle) }
        else if let searched { empty.set(title: "No results for “\(searched)”", hint: "Check the spelling, or turn off Match Case or Regular Expression.") }
        else { empty.set(title: "Search the project", hint: "Type a text and press Return.") }
    }

    func set(results: [ResultLine], status: String? = nil, isCut: Bool = false) {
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
        else if !search.isHidden {
            titleLabel.stringValue = results.isEmpty ? "" : Self.count(results.count, "result") + " in " + Self.count(groups.count, "file")
                + (isCut ? ", and there are more" : "")
        }
        isCurrent = true
        unticked = []
        refreshNewTexts()
        updateEmpty()
        outline.reloadData()
        if groups.count <= 30 { outline.expandItem(nil, expandChildren: true) }
    }

    @objc private func doSearch() {
        let q = search.stringValue
        guard !q.isEmpty else { if isReplacing { clear() }; return }
        list(q)
    }

    private func list(_ q: String) {
        searched = q
        isCurrent = false
        undoable = []
        isAnotherList = isWriting
        updateReplaceButton()
        titleLabel.stringValue = "Searching…"
        guard !isWriting else { return }   // it would read some files as they were and some as they are now: `endWriting` does it
        onSearch?(q, caseBox.state == .on, regexBox.state == .on)
    }

    // MARK: Replacing

    /// The lines of the list have a box and a new text.
    var isReplacing: Bool { proposal != nil || replaceToggle.state == .on && !search.isHidden }

    private func showsReplacement() {
        for v in [replaceButton, undoButton] as [NSView] { v.isHidden = !isReplacing }
        let hasField = isReplacing && proposal == nil
        replacement.isHidden = !hasField
        (hasField ? underSearch : underReplacement).isActive = false
        (hasField ? underReplacement : underSearch).isActive = true
        NSLayoutConstraint.deactivate(proposal == nil ? besideTitle : besideReplacement)
        NSLayoutConstraint.activate(proposal == nil ? besideReplacement : besideTitle)
        refreshNewTexts()
    }

    /// Finding stops at some lines of each file; the list to replace from has them all.
    @objc private func replaceToggled() {
        showsReplacement()
        outline.reloadData()
        if isReplacing { doSearch(); window?.makeFirstResponder(replacement.field) }
    }

    private func refreshNewTexts() {
        newTexts = []
        if proposal != nil {
            // Shorter once what was done has left the list: it is not to be done again.
            newTexts = groups.indices.map { g in proposed.indices.contains(g) && proposed[g].count == groups[g].lines.count ? proposed[g] : groups[g].lines.map { _ in nil } }
        } else if isReplacing {
            let rule = searched.map { ProjectReplace.Rule(query: $0, replacement: replacement.field.stringValue,
                                                          caseSensitive: caseBox.state == .on, regex: regexBox.state == .on) }
            newTexts = groups.map { $0.lines.map { rule?.newText(for: $0) } }
        }
        updateReplaceButton()
    }

    private var ticked: [ProjectReplace.Change] {
        newTexts.enumerated().flatMap { g, texts in
            texts.enumerated().compactMap { i, text in
                guard let text, !unticked.contains(Place(g: g, i: i)) else { return nil }
                return ProjectReplace.Change(match: groups[g].lines[i], newText: text)
            }
        }
    }

    private func updateReplaceButton() {
        undoButton.isHidden = !isReplacing || undoable.isEmpty && !(canUndo && proposal != nil)
        if let proposal {
            replaceButton.title = proposal.verb
            replaceButton.invalidateIntrinsicContentSize()
            replaceButton.isEnabled = isCurrent && !isWriting   // with nothing ticked the rest of it is still to do
            return
        }
        let n = isCurrent ? ticked.count : 0
        // Nothing to put instead takes the matches away: better said than guessed.
        replaceButton.title = (replacement.field.stringValue.isEmpty ? "Remove" : "Replace") + (n > 0 ? " \(n)" : "")
        replaceButton.invalidateIntrinsicContentSize()
        replaceButton.isEnabled = n > 0 && !isWriting && isReplacing && search.stringValue == searched
    }

    func controlTextDidChange(_ note: Notification) {
        if note.object as? NSTextField === replacement.field {
            refreshNewTexts()
            reloadRows()
        } else {
            updateReplaceButton()
        }
    }

    private func reloadRows() {
        outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<outline.numberOfRows), columnIndexes: [0])
    }

    private func tickState(ofGroup g: Int) -> NSControl.StateValue? {
        let places = newTexts[g].indices.filter { newTexts[g][$0] != nil }.map { Place(g: g, i: $0) }
        guard !places.isEmpty else { return nil }
        let on = places.count { !unticked.contains($0) }
        return on == 0 ? .off : on == places.count ? .on : .mixed
    }

    private func tick(_ item: Any) {
        if let g = item as? Group {
            let all = newTexts[g.index].indices.map { Place(g: g.index, i: $0) }
            if tickState(ofGroup: g.index) == .on { unticked.formUnion(all) } else { unticked.subtract(all) }
        } else if let l = item as? Line, newTexts[l.g][l.i] != nil {
            unticked.formSymmetricDifference([Place(g: l.g, i: l.i)])
        }
        updateReplaceButton()
        reloadRows()
    }

    @objc private func checkTapped(_ sender: NSView) {
        if let item = outline.item(atRow: outline.row(for: sender)) { tick(item) }
    }

    @objc private func replaceTicked() {
        let changes = ticked
        guard replaceButton.isEnabled, proposal != nil || !changes.isEmpty else { return }
        isCurrent = false   // once: what is left in the list may have moved
        sent = changes
        isWriting = true
        updateReplaceButton()
        titleLabel.stringValue = proposal?.doing ?? "Replacing…"
        if let proposal { proposal.apply(changes) } else { onReplace?(changes) }
    }

    /// Whether the list is still the one that was written from.
    private func endWriting() -> Bool {
        let isSameList = !isAnotherList
        isWriting = false; isAnotherList = false; sent = []
        updateReplaceButton()
        if !isSameList, !search.isHidden, let searched { list(searched) }
        return isSameList
    }

    /// The ones replaced leave the list; it can be replaced from again after another search.
    func replaced(_ n: Int, leftAlone: [ResultLine], records: [ProjectReplace.Record]) {
        struct Match: Hashable { var path: String, line: Int, column: Int; init(_ r: ResultLine) { path = r.path; line = r.line; column = r.column } }
        let gone = Set(sent.map { Match($0.match) }).subtracting(leftAlone.map(Match.init))
        guard endWriting() else { return }
        let done = (proposal.map { $0.done + (n > 0 ? ": \(Self.count(n, "change"))" : "") } ?? "Replaced \(n)") + (n > 0 || proposal == nil ? " in \(Self.count(records.count, "file"))" : "")
        var status = done + "."
        if !leftAlone.isEmpty { status += " \(leftAlone.count) left alone: changed since \(proposal == nil ? "the search" : "they were listed"), or in another encoding." }
        proposed = []
        set(results: groups.flatMap(\.lines).filter { !gone.contains(Match($0)) }, status: status)
        if groups.isEmpty { empty.set(title: done) }
        isCurrent = false
        undoable = records
        canUndo = proposal != nil
        updateReplaceButton()
    }

    @objc private func undoReplace() {
        let records = undoable
        undoable = []
        canUndo = false
        isWriting = true
        updateReplaceButton()
        titleLabel.stringValue = "Undoing…"
        if let proposal { proposal.undo(records) } else { onUndoReplace?(records) }
    }

    /// What was asked for could not be done, and nothing was written.
    func gaveUp(_ why: String) {
        guard endWriting() else { return }
        titleLabel.stringValue = why
    }

    func undone(_ n: Int, of total: Int) {
        guard endWriting() else { return }
        titleLabel.stringValue = "Undone in \(Self.count(n, "file"))."
            + (n < total ? " \(total - n) changed since and left as \(total - n == 1 ? "it is" : "they are")." : "")
        if groups.isEmpty { empty.set(title: "Undone", hint: proposal == nil ? "Press Return in the search field to list the matches again." : "") }
    }

    static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    var emptyForTesting: EmptyState { empty }
    var statusForTesting: String { titleLabel.stringValue }
    var replaceTitleForTesting: String { replaceButton.title }
    var canReplaceForTesting: Bool { replaceButton.isEnabled }
    var regexForTesting: Bool { get { regexBox.state == .on } set { regexBox.state = newValue ? .on : .off } }
    func typeReplacementForTesting(_ s: String) {
        replacement.field.stringValue = s
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: replacement.field))
    }
    func typeQueryForTesting(_ s: String) {
        search.stringValue = s
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
    }
    func tickForTesting(row: Int) { if let item = outline.item(atRow: row) { tick(item) } }
    func replaceForTesting() { replaceTicked() }
    func undoForTesting() { undoReplace() }
    /// Each row as it reads: its check box, then its text.
    var rowsForTesting: [String] {
        (0..<outline.numberOfRows).compactMap { row in
            guard let item = outline.item(atRow: row) else { return nil }
            let mark: String
            switch isReplacing ? tickState(of: item) : .on {
            case nil: mark = "– "
            case .some(.on): mark = isReplacing ? "☑ " : ""
            case .some(.off): mark = "☐ "
            default: mark = "⊟ "
            }
            return mark + text(for: item, theme: ChromeTheme.current(for: outline)).string
        }
    }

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

    private func tickState(of item: Any) -> NSControl.StateValue? {
        if let g = item as? Group { return tickState(ofGroup: g.index) }
        guard let l = item as? Line, newTexts[l.g][l.i] != nil else { return nil }
        return unticked.contains(Place(g: l.g, i: l.i)) ? .off : .on
    }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let tf = NSTextField(labelWithString: "")
        tf.lineBreakMode = .byTruncatingTail
        tf.attributedStringValue = text(for: item, theme: ChromeTheme.current(for: o))
        guard isReplacing else { return tf }
        let check = FlatToggleButton(title: "", target: self, action: #selector(checkTapped(_:)))
        check.allowsMixedState = true
        let state = tickState(of: item)
        check.state = state ?? .off
        check.isHidden = state == nil
        check.setAccessibilityLabel("Replace " + tf.stringValue)
        check.setContentHuggingPriority(.required, for: .horizontal)
        check.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSView()
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addSubview(check); row.addSubview(tf)
        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            tf.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 2),
            tf.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
            tf.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func text(for item: Any, theme: ChromeTheme) -> NSAttributedString {
        if let g = item as? Group {
            let p = groups[g.index].path
            let rel = p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : p
            // Folio: the file name in ink, its folder and the match count in quiet mono.
            let s = NSMutableAttributedString(string: (rel as NSString).lastPathComponent,
                                              attributes: [.font: UI.Font.ui(UI.Font.base, .medium), .foregroundColor: UI.dynamic { $0.text }])
            let folder = (rel as NSString).deletingLastPathComponent
            s.append(NSAttributedString(string: "   \(folder.isEmpty ? "" : folder + "   ")\(groups[g.index].lines.count)",
                                        attributes: [.font: UI.Font.monoUI(11), .foregroundColor: UI.dynamic { $0.mutedText }]))
            return s
        }
        guard let l = item as? Line else { return NSAttributedString() }
        let r = groups[l.g].lines[l.i]
        let trimmed = r.text.trimmingCharacters(in: .whitespaces)
        let lead = (r.text as NSString).range(of: trimmed).location
        let s = NSMutableAttributedString(string: "\(r.line + 1)   ", attributes: [
            .font: UI.Font.monoUI(11), .foregroundColor: UI.dynamic { $0.mutedText }])
        if let mark = r.mark { s.append(NSAttributedString(string: "●  ", attributes: [.font: UI.Font.ui(10), .foregroundColor: mark])) }
        let body = NSMutableAttributedString(string: String(trimmed.prefix(300)),
                                             attributes: [.font: UI.Font.monoUI(12), .foregroundColor: UI.dynamic { $0.text }])
        let hl = NSRange(location: r.column - lead, length: r.length)
        if hl.location >= 0, NSMaxRange(hl) <= body.length {
            if isReplacing, let new = newTexts[l.g][l.i], !unticked.contains(Place(g: l.g, i: l.i)) {
                body.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: UI.Status.danger], range: hl)
                body.insert(NSAttributedString(string: new.replacingOccurrences(of: "\n", with: "↩"), attributes: [
                    .font: UI.Font.monoUI(12), .foregroundColor: UI.dynamic { $0.text },
                    .backgroundColor: UI.Status.success.withAlphaComponent(0.22)]), at: NSMaxRange(hl))
            } else {
                body.addAttributes([.backgroundColor: Self.matchHighlight(theme)], range: hl)
            }
        }
        s.append(body)
        return s
    }
}

/// Find in project: ripgrep if available, otherwise a Swift fallback scan.
enum ProjectSearch {
    struct Found {
        var lines: [ResultLine] = []
        /// There are more than the list holds.
        var isCut = false
    }
    static let limit = 5000

    /// - Parameter all: every match of a file, for a list to replace from; else at most 200 lines of each.
    static func run(query: String, root: String, caseSensitive: Bool, regex: Bool, excluded: [String], all: Bool = false) async -> Found {
        if Shell.which("rg") != nil {
            var args = ["--json", "--max-filesize", "2M", "--max-columns", "400"]
            if !all { args += ["--max-count", "200"] }
            if !caseSensitive { args.append("-i") }
            if !regex { args.append("-F") }
            for e in excluded { args += ["-g", "!\(e)"] }
            args += ["-e", query, "."]
            // A one-letter search prints hundreds of megabytes; the list stops at 5,000 lines anyway.
            let most = 16 << 20
            guard let r = try? await Shell.run("rg", args, cwd: root, stopsOnCancel: true, outputLimit: most),
                  !Task.isCancelled else { return Found() }
            return await Task.detached {
                var found = parseRipgrep(r.stdout, root: root)
                if r.stdout.utf8.count >= most { found.isCut = true }
                return found
            }.value
        }
        let scan = Task.detached { fallback(query: query, root: root, caseSensitive: caseSensitive, regex: regex, excluded: Set(excluded)) }
        return await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
    }

    private static func parseRipgrep(_ out: String, root: String) -> Found {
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
            // Only the end of the line: a character less at the start would put every column off.
            var bytes = Array(lineText.utf8)
            while let last = bytes.last, last == 10 || last == 13 { bytes.removeLast() }
            let text = String(decoding: bytes, as: UTF8.self)
            for sm in (d["submatches"] as? [[String: Any]]) ?? [] {
                let s = sm["start"] as? Int ?? 0, e = sm["end"] as? Int ?? 0
                let prefix = String(decoding: bytes.prefix(min(s, bytes.count)), as: UTF8.self)
                let match = String(decoding: bytes[min(s, bytes.count)..<min(e, bytes.count)], as: UTF8.self)
                results.append(ResultLine(path: path, line: lineNo - 1, column: (prefix as NSString).length,
                                          length: (match as NSString).length, text: text))
                if results.count > limit { return Found(lines: Array(results.prefix(limit)), isCut: true) }
            }
        }
        return Found(lines: results)
    }

    private static func fallback(query: String, root: String, caseSensitive: Bool, regex: Bool, excluded: Set<String>) -> Found {
        var results: [ResultLine] = []
        let opts: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        let re = regex ? try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : [.caseInsensitive]) : nil
        FileWalk.files(in: root, excluded: excluded) { rel in
            guard !Task.isCancelled else { return false }
            let path = root + "/" + rel
            guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size < 2_000_000,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { return true }
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                let l = line.hasSuffix("\r") ? String(line.dropLast()) : line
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
                if results.count > limit { return false }
            }
            return true
        }
        return Found(lines: Array(results.prefix(limit)), isCut: results.count > limit)
    }
}
