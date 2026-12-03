import AppKit
import IDEmCore
import IDEmEditor
import IDEmSyntax

/// The default view of a review file: its diff against the merge base, AI findings as cards under their lines, and an
/// inline composer for the reviewer's own comments on a line selection.
@MainActor public final class ReviewDiffView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    public var onAddComment: ((_ startLine: Int, _ endLine: Int, _ body: String) -> Void)?
    public var onStatus: ((String, FindingStatus, String?) -> Void)?
    public var onEdit: ((ReviewFinding) -> Void)?

    enum Row {
        case header(String)
        case line(ReviewDiffLine)
        case card(ReviewFinding)
        case composer(start: Int, end: Int)
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var rows: [Row] = []
    private var lineStrings: [Int: NSAttributedString] = [:]
    private var file: ReviewDiffFile?
    private var findings: [ReviewFinding] = []
    private var language: Language = .plain
    private lazy var theme = EditorTheme.current(for: effectiveAppearance)
    private var selection: ClosedRange<Int>?
    private var composer: ClosedRange<Int>?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.selectionHighlightStyle = .none
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        theme = EditorTheme.current(for: effectiveAppearance)
        rebuild()
    }

    // MARK: State

    public func update(file: ReviewDiffFile?, findings: [ReviewFinding], language: Language) {
        if file?.path != self.file?.path {
            selection = nil
            composer = nil
        }
        self.file = file
        self.findings = findings.filter(\.anchored)
        self.language = language
        theme = EditorTheme.current(for: effectiveAppearance)
        rebuild()
    }

    public var rowCount: Int { rows.count }
    var tableView: NSTableView { table }
    public var selectedRange: ClosedRange<Int>? { selection }
    public var composerRange: ClosedRange<Int>? { composer }

    /// Starts a comment on a range of head lines; the composer appears under the last line of the range.
    public func beginComment(startLine: Int, endLine: Int) {
        composer = min(startLine, endLine)...max(startLine, endLine)
        rebuild()
    }

    /// Submits the open composer. Returns false when there is none or the text is empty.
    @discardableResult
    public func submitComment(_ body: String) -> Bool {
        guard let range = composer else { return false }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        onAddComment?(range.lowerBound, range.upperBound, text)
        composer = nil
        rebuild()
        return true
    }

    public func cancelComment() {
        composer = nil
        rebuild()
    }

    private func click(line: Int, extend: Bool) {
        if extend, let range = selection {
            selection = min(range.lowerBound, line)...max(range.upperBound, line)
        } else {
            selection = line...line
        }
        rebuild()
    }

    private func rebuild() {
        rows = []
        lineStrings.removeAll()
        guard let file else { table.reloadData(); return }
        for hunk in file.hunks {
            rows.append(.header(hunk.header))
            for line in hunk.lines {
                rows.append(.line(line))
                guard let number = line.newLine else { continue }
                for finding in findings where finding.file == file.path && finding.line == number {
                    rows.append(.card(finding))
                }
                if let range = composer, range.upperBound == number {
                    rows.append(.composer(start: range.lowerBound, end: range.upperBound))
                }
            }
        }
        highlightLines()
        table.reloadData()
    }

    /// Highlights the diff's lines as one document, so multi-line constructs keep their colours, then slices it.
    private func highlightLines() {
        let lineRows = rows.enumerated().compactMap { index, row -> (Int, ReviewDiffLine)? in
            if case .line(let line) = row { return (index, line) }
            return nil
        }
        guard !lineRows.isEmpty else { return }
        let text = lineRows.map { $0.1.content }.joined(separator: "\n")
        let ns = text as NSString
        let base = NSMutableAttributedString(string: text, attributes: [
            .font: codeFont, .foregroundColor: theme.foreground])
        if language != .plain, ns.length < 3_000_000 {
            let highlighter = SyntaxHighlighter(language: language)
            highlighter.reset(text: ns)
            for token in highlighter.tokens(in: NSRange(location: 0, length: ns.length)) {
                if let color = theme.colors[token.kind] { base.addAttribute(.foregroundColor, value: color, range: token.range) }
            }
        }
        var offset = 0
        for (index, line) in lineRows {
            let length = (line.content as NSString).length
            lineStrings[index] = base.attributedSubstring(from: NSRange(location: offset, length: length))
            offset += length + 1
        }
    }

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let width = max(320, tableView.bounds.width - 4)
        switch rows[row] {
        case .header: return 22
        case .line(let line):
            return max(20, FindingCardView.textHeight(line.content, font: codeFont, width: width - 130) + 6)
        case .card(let finding): return FindingCardView.height(for: finding, width: width - 130)
        case .composer: return 132
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        switch rows[row] {
        case .header(let text):
            return Self.textCell(tableView, id: "header", string: text, font: codeFont, color: .tertiaryLabelColor)
        case .line(let line):
            let id = NSUserInterfaceItemIdentifier("line")
            let cell: DiffLineRowView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? DiffLineRowView { cell = reused }
            else { cell = DiffLineRowView(frame: .zero); cell.identifier = id }
            cell.configure(line: line, code: lineStrings[row] ?? NSAttributedString(string: line.content),
                           selected: line.newLine.map { selection?.contains($0) ?? false } ?? false)
            cell.onClick = { [weak self] extend in
                guard let number = line.newLine else { return }
                self?.click(line: number, extend: extend)
            }
            cell.onComment = { [weak self] in
                guard let self, let number = line.newLine else { return }
                if let range = self.selection, range.contains(number) { self.beginComment(startLine: range.lowerBound, endLine: range.upperBound) }
                else { self.beginComment(startLine: number, endLine: number) }
            }
            return cell
        case .card(let finding):
            let id = NSUserInterfaceItemIdentifier("card")
            let card: FindingCardView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? FindingCardView { card = reused }
            else { card = FindingCardView(frame: .zero); card.identifier = id }
            card.configure(finding, readOnly: false)
            card.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
            card.onEdit = { [weak self] in self?.onEdit?(finding) }
            return card
        case .composer(let start, let end):
            let id = NSUserInterfaceItemIdentifier("composer")
            let view: DiffComposerView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? DiffComposerView { view = reused }
            else { view = DiffComposerView(frame: .zero); view.identifier = id }
            view.configure(start: start, end: end)
            view.onSubmit = { [weak self] body in _ = self?.submitComment(body) }
            view.onCancel = { [weak self] in self?.cancelComment() }
            return view
        }
    }

    private static func textCell(_ tableView: NSTableView, id: String, string: String, font: NSFont,
                                 color: NSColor) -> NSTextField {
        let identifier = NSUserInterfaceItemIdentifier(id)
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField { field = reused }
        else {
            field = NSTextField(wrappingLabelWithString: "")
            field.identifier = identifier
            field.font = font
            field.maximumNumberOfLines = 0
            field.isSelectable = true
        }
        field.stringValue = string
        field.textColor = color
        return field
    }
}

/// One diff line: old and new numbers, a "+" that starts a comment, and the code.
@MainActor final class DiffLineRowView: NSTableCellView {
    var onClick: ((Bool) -> Void)?
    var onComment: (() -> Void)?

    private let oldNumber = NSTextField(labelWithString: "")
    private let newNumber = NSTextField(labelWithString: "")
    private let plus = NSButton(title: "+", target: nil, action: nil)
    private let code = NSTextField(wrappingLabelWithString: "")
    private let background = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for l in [oldNumber, newNumber] {
            l.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            l.textColor = .tertiaryLabelColor
            l.alignment = .right
            l.translatesAutoresizingMaskIntoConstraints = false
            l.widthAnchor.constraint(equalToConstant: 34).isActive = true
        }
        plus.isBordered = false
        plus.wantsLayer = true
        plus.layer?.cornerRadius = 4
        plus.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        plus.attributedTitle = NSAttributedString(string: "+", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.controlAccentColor])
        plus.toolTip = "Comment on this line (shift-click a second line to cover a range)"
        plus.target = self
        plus.action = #selector(commentTapped)
        plus.translatesAutoresizingMaskIntoConstraints = false
        plus.widthAnchor.constraint(equalToConstant: 20).isActive = true
        plus.heightAnchor.constraint(equalToConstant: 18).isActive = true
        code.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        code.maximumNumberOfLines = 0
        code.isSelectable = true
        code.setContentCompressionResistancePriority(.init(250), for: .horizontal)

        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        let row = NSStackView(views: [oldNumber, newNumber, plus, code])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The "+" that starts a comment. Hidden on deleted lines, which have no head line to anchor to.
    var commentButton: NSButton { plus }

    func configure(line: ReviewDiffLine, code attributed: NSAttributedString, selected: Bool) {
        oldNumber.stringValue = line.oldLine.map(String.init) ?? ""
        newNumber.stringValue = line.newLine.map(String.init) ?? ""
        plus.isHidden = line.newLine == nil
        code.attributedStringValue = attributed
        code.preferredMaxLayoutWidth = max(200, bounds.width - 130)
        let tint: NSColor
        switch line.kind {
        case .addition: tint = NSColor.systemGreen.withAlphaComponent(0.14)
        case .deletion: tint = NSColor.systemRed.withAlphaComponent(0.14)
        case .context: tint = .clear
        }
        background.wantsLayer = true
        background.layer?.backgroundColor = (selected ? NSColor.controlAccentColor.withAlphaComponent(0.22) : tint).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(event.modifierFlags.contains(.shift))
    }

    @objc private func commentTapped() { onComment?() }
}

/// The inline composer under a line selection.
@MainActor final class DiffComposerView: NSTableCellView {
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let title = NSTextField(labelWithString: "")
    private let text = NSTextView()
    private let scroll = NSScrollView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor
        text.isRichText = false
        text.font = .systemFont(ofSize: 12)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let add = NSButton(title: "Add comment", target: self, action: #selector(submit))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        for b in [add, cancel] { b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 11) }
        let buttons = NSStackView(views: [add, cancel])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        let stack = NSStackView(views: [title, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 120, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 70),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(start: Int, end: Int) {
        title.stringValue = start == end ? "Comment on line \(end)" : "Comment on lines \(start)–\(end)"
        text.string = ""
    }

    @objc private func submit() { onSubmit?(text.string) }
    @objc private func cancel() { onCancel?() }
}
