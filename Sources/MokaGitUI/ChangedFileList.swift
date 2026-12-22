import AppKit
import MokaCore
import MokaGit

/// A changed file as every list of them shows it: its icon, what happened to it, its name and folder, and the lines
/// added and removed; and, for the hosts that have them, dots, a warning and a checkbox.
public struct ChangedFileItem: Equatable {
    public enum Change: String, Sendable {
        case added = "A", modified = "M", deleted = "D", renamed = "R"

        public init(_ kind: ChangedFile.Kind) {
            switch kind {
            case .added, .copied: self = .added
            case .deleted: self = .deleted
            case .renamed: self = .renamed
            case .modified, .typeChanged, .other: self = .modified
            }
        }

        var name: String {
            switch self {
            case .added: return "Added"
            case .modified: return "Modified"
            case .deleted: return "Deleted"
            case .renamed: return "Renamed"
            }
        }
    }

    public var path: String
    public var oldPath: String?
    public var change: Change
    /// Nil when nobody counted them.
    public var stats: Stats?
    /// One per thing to look at in the file, such as a finding, in its colour.
    public var dots: [NSColor]
    public var warning: String?
    /// Nil: the row has no checkbox.
    public var isChecked: Bool?

    public struct Stats: Equatable, Sendable {
        public var added, removed: Int
        public init(added: Int, removed: Int) { self.added = added; self.removed = removed }
    }

    public init(path: String, oldPath: String? = nil, change: Change, stats: Stats? = nil, dots: [NSColor] = [],
                warning: String? = nil, isChecked: Bool? = nil) {
        self.path = path; self.oldPath = oldPath == path ? nil : oldPath; self.change = change; self.stats = stats
        self.dots = dots; self.warning = warning; self.isChecked = isChecked
    }

    var tip: String {
        var lines = ["\(change.name): \(path)"]
        if let oldPath { lines.append("From \(oldPath)") }
        if let warning { lines.append("⚠︎ \(warning)") }
        return lines.joined(separator: "\n")
    }
}

/// Files under a heading; without a title, just the files.
public struct ChangedFileGroup: Equatable {
    public var title: String?
    public var files: [ChangedFileItem]
    public init(title: String? = nil, files: [ChangedFileItem]) { self.title = title; self.files = files }
}

/// The list of changed files beside a diff. Files are known by their position over all groups.
@MainActor public final class ChangedFileList: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    /// The user chose a file, with the mouse or the arrow keys.
    public var onSelect: ((Int) -> Void)?
    /// The user double-clicked a file.
    public var onOpen: ((Int) -> Void)?
    public var onCheck: ((Int, Bool) -> Void)?
    /// What the checkbox stands for, as its tooltip.
    public var checkTip = ""
    /// The context menu of a file.
    public var menuItems: ((Int) -> [NSMenuItem])?

    public private(set) var groups: [ChangedFileGroup] = []
    public private(set) var selectedIndex: Int?
    public var files: [ChangedFileItem] { groups.flatMap(\.files) }

    private enum Row { case heading(String, Int), file(Int, ChangedFileItem) }
    private var rows: [Row] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var selecting = false
    private var themeObserver: NSObjectProtocol?

    public override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        let column = NSTableColumn(identifier: .init("file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        UIStyle.styleTable(table)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(doubleClicked)
        table.setAccessibilityIdentifier("changed-files")
        table.setAccessibilityLabel("Changed files")
        let menu = NSMenu(); menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        GitKit.fill(scroll, in: self, insets: NSEdgeInsets(top: UI.Space.xs, left: 0, bottom: 0, right: 0))
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }
    public required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); reload() }

    // MARK: Content

    /// Replaces the files. The selection stays on the file it was on, if it is still there.
    public func show(_ groups: [ChangedFileGroup]) {
        guard groups != self.groups else { return }
        let path = selectedIndex.map { files[$0].path }
        self.groups = groups
        var next = 0
        rows = groups.filter { !$0.files.isEmpty }.flatMap { group -> [Row] in
            let files = group.files.map { file -> Row in defer { next += 1 }; return .file(next, file) }
            return (group.title.map { [.heading($0, group.files.count)] } ?? []) + files
        }
        selectedIndex = path.flatMap { path in files.firstIndex { $0.path == path } }
        reload()
    }

    /// Selects a file without telling the host, and scrolls to it.
    public func select(_ index: Int?) {
        selectedIndex = index.flatMap { files.indices.contains($0) ? $0 : nil }
        syncSelection()
    }

    private func reload() {
        selecting = true
        table.reloadData()
        selecting = false
        syncSelection()
    }

    private func syncSelection() {
        selecting = true
        defer { selecting = false }
        guard let row = rows.firstIndex(where: { if case .file(let i, _) = $0 { return i == selectedIndex } else { return false } }) else {
            table.deselectAll(nil)
            return
        }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func file(at row: Int) -> Int? {
        guard rows.indices.contains(row), case .file(let i, _) = rows[row] else { return nil }
        return i
    }

    /// What the rows read, for tests: headings, and each file's letter, name, folder and counts.
    public var textForTesting: [String] {
        rows.indices.compactMap { (tableView(table, viewFor: nil, row: $0) as? ChangedFileCell)?.text ?? heading($0) }
    }
    private func heading(_ row: Int) -> String? {
        if case .heading(let title, let count) = rows[row] { return "\(title) \(count)" }
        return nil
    }
    /// Chooses a file as a click does, for tests.
    public func chooseForTesting(_ index: Int) {
        guard let row = rows.indices.first(where: { file(at: $0) == index }) else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
    }
    func menuForTesting(_ index: Int) -> [NSMenuItem] { menuItems?(index) ?? [] }

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .heading = rows[row] { return row == 0 ? UI.Control.row : 32 }
        return UI.Control.row
    }
    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { file(at: row) != nil }
    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .heading(let title, let count): return ChangedFileHeading(title: title, count: count)
        case .file(let index, let item):
            let cell = ChangedFileCell(item, in: self, checkTip: checkTip)
            cell.onCheck = { [weak self] on in self?.onCheck?(index, on) }
            return cell
        }
    }
    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, let index = file(at: table.selectedRow), index != selectedIndex else { return }
        selectedIndex = index
        onSelect?(index)
    }

    @objc private func doubleClicked() { if let index = file(at: table.clickedRow) { onOpen?(index) } }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = file(at: table.clickedRow).flatMap { menuItems?($0) } ?? []
    }
}

/// "LAST TURN  3" above a group.
@MainActor private final class ChangedFileHeading: NSTableCellView {
    init(title: String, count: Int) {
        super.init(frame: .zero)
        let name = ThemedLabel(title.uppercased(), size: 11, weight: .semibold, role: .secondary)
        name.setAccessibilityLabel(title)
        let number = ThemedLabel("\(count)", size: 11, role: .secondary)
        for v in [name, number] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.m), name.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            number.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: UI.Space.s),
            number.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
            number.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -UI.Space.s),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor private final class ChangedFileCell: NSTableCellView {
    var onCheck: ((Bool) -> Void)?
    let text: String

    init(_ file: ChangedFileItem, in view: NSView, checkTip: String) {
        let t = ChromeTheme.current(for: view)
        let icon = NSImageView()
        icon.image = FileIcon.image(for: file.path, in: view)
        let letter = NSTextField(labelWithString: "")
        letter.attributedStringValue = NSAttributedString(string: file.change.rawValue, attributes: [
            .font: UI.Font.monoUI(11), .foregroundColor: UIStyle.statusColor(file.change.rawValue, in: t)])

        let name = NSTextField(labelWithString: "")
        let folder = (file.path as NSString).deletingLastPathComponent
        var ink: [NSAttributedString.Key: Any] = [.font: UI.Font.ui(13), .foregroundColor: file.change == .deleted ? t.secondaryText : t.text]
        if file.change == .deleted { ink[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        let title = NSMutableAttributedString(string: (file.path as NSString).lastPathComponent, attributes: ink)
        if !folder.isEmpty {
            title.append(NSAttributedString(string: "  " + folder, attributes: [.font: UI.Font.ui(11), .foregroundColor: t.mutedText]))
        }
        // The folder gives way first: it comes last. An attributed text cuts by its own style, not by the field's.
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        title.addAttribute(.paragraphStyle, value: cut, range: NSRange(location: 0, length: title.length))
        name.attributedStringValue = title
        name.lineBreakMode = .byTruncatingTail
        name.cell?.usesSingleLineMode = true
        name.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        name.setContentHuggingPriority(.init(1), for: .horizontal)

        var views: [NSView] = [icon, letter, name]
        if file.warning != nil {
            let sign = NSImageView()
            sign.image = FolioIconButton.glyph("exclamationmark.triangle", size: 13)
            sign.setAccessibilityLabel("Warning")
            sign.contentTintColor = UI.Status.warning
            views.append(sign)
        }
        if !file.dots.isEmpty {
            let dots = NSMutableAttributedString()
            for color in file.dots.prefix(5) { dots.append(NSAttributedString(string: "●", attributes: [.font: UI.Font.ui(9), .foregroundColor: color])) }
            if file.dots.count > 5 {
                dots.append(NSAttributedString(string: " +\(file.dots.count - 5)", attributes: [.font: UI.Font.ui(11), .foregroundColor: t.secondaryText]))
            }
            let label = NSTextField(labelWithString: "")
            label.attributedStringValue = dots
            views.append(label)
        }
        if let stats = file.stats {
            let label = NSTextField(labelWithString: "")
            label.attributedStringValue = ChangeStats.text(added: stats.added, removed: stats.removed, in: t, leadingGap: false)
            views.append(label)
        }
        let check = file.isChecked.map { on in
            let button = FlatToggleButton(title: "", target: nil, action: nil)
            button.state = on ? .on : .off
            button.toolTip = checkTip
            button.setAccessibilityLabel(checkTip)
            return button
        }
        if let check { views.append(check) }
        text = ([file.change.rawValue, title.string] + (file.stats.map { ["+\($0.added) −\($0.removed)"] } ?? [])).joined(separator: " ")
        super.init(frame: .zero)

        check?.target = self; check?.action = #selector(checked(_:))
        for v in views where v !== name { v.setContentCompressionResistancePriority(.required, for: .horizontal); v.setContentHuggingPriority(.required, for: .horizontal) }
        let row = NSStackView(views: views)
        row.spacing = UI.Space.s
        row.setCustomSpacing(6, after: icon)
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16), letter.widthAnchor.constraint(equalToConstant: 10),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.m), row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: check == nil ? -UI.Space.m : -UI.Space.xs),
        ])
        toolTip = file.tip
        setAccessibilityLabel(file.tip + (file.dots.isEmpty ? "" : ", \(file.dots.count) to look at"))
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func checked(_ sender: NSButton) { onCheck?(sender.state == .on) }
}

/// The panes of a review, divided the same way everywhere. Where the user puts a divider is remembered for all of them.
@MainActor public enum ReviewPanes {
    /// The changed files on the left, the diff on the right.
    public static func files(_ list: NSView, _ diff: NSView) -> PaneSplitView {
        let split = remembering("Moka.reviewFilesWidth", sideBySide: true, length: 260) { .first($0) }
        split.minimums = (160, 320)
        split.setPanes(list, diff)
        return split
    }

    /// What there is to read about a file under its diff.
    public static func notes(_ diff: NSView, _ notes: NSView) -> PaneSplitView {
        let split = remembering("Moka.reviewNotesHeight", sideBySide: false, length: 240) { .second($0) }
        split.minimums = (120, 80)
        split.setPanes(diff, notes)
        return split
    }

    private static func remembering(_ key: String, sideBySide: Bool, length: CGFloat,
                                    _ position: (CGFloat) -> PaneSplitView.Position) -> PaneSplitView {
        let kept = UserDefaults.standard.double(forKey: key)
        let split = PaneSplitView(sideBySide: sideBySide, position: position(kept > 0 ? kept : length))
        split.defaultPosition = position(length)
        split.onUserMove = { moved in
            switch moved {
            case .first(let l), .second(let l): UserDefaults.standard.set(Double(l), forKey: key)
            case .fraction: break
            }
        }
        return split
    }
}
