import AppKit
import MokaCore

struct TurnFile: Codable, Equatable, Sendable {
    var path: String
    var added: Int
    var removed: Int = 0
}

/// The glyphs beside file names. Moka's own: the system's file-type icons are those of whichever app opens the type
/// (PhpStorm for .php, say), though these files open in Moka.
@MainActor enum FileGlyph {
    /// A row that opens its file here when clicked.
    static func open(size: CGFloat = 14) -> NSImage? { MokaCore.FolioIconButton.glyph("arrow.up.forward.square", size: size, label: "Open") }
    /// A file that is only named.
    static func file(size: CGFloat = 14) -> NSImage? { MokaCore.FolioIconButton.glyph("doc", size: size, label: "File") }
}

@MainActor final class TurnFileRow: ClickRow {}

/// The files the agent edited during a turn, between hairlines: each name with its `+n` in meadow and `−n` in poppy,
/// collapsed after four, and a full-width "Review changes ›" that opens the review. The last turn that changed files has
/// Undo Turn beside it or, once undone, Redo Turn alone.
@MainActor final class TurnSummaryView: NSView {
    static let collapsedCount = 4
    static let rowHeight: CGFloat = 30
    private let allChanges = FolioButton(.secondary, title: "Review Changes", chevron: true)
    private let undoButton = FolioButton(.secondary, title: "Undo Turn")
    /// Keeps Redo Turn at its own width when it is alone.
    private let filler = NSView()
    private let list = NSStackView()
    private let more = NSButton(title: "", target: nil, action: nil)
    private let topRule = HairlineView()
    private let bottomRule = HairlineView()
    private var expanded = false
    private var files: [TurnFile] = []
    private var undo: TurnUndo?
    private var ctx: TranscriptContext?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        allChanges.target = self; allChanges.action = #selector(openReview)
        allChanges.stretches = true
        allChanges.toolTip = "Review all the session's changes"
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 0
        more.isBordered = false
        more.target = self; more.action = #selector(toggle)
        undoButton.target = self; undoButton.action = #selector(undoTapped)
        let actions = NSStackView(views: [allChanges, undoButton, filler])
        actions.spacing = 8
        let stack = NSStackView(views: [topRule, list, more, actions, bottomRule])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 0
        stack.setCustomSpacing(6, after: topRule)
        stack.setCustomSpacing(8, after: list)
        stack.setCustomSpacing(8, after: more)
        stack.setCustomSpacing(14, after: actions)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for v in [topRule, list, actions, bottomRule] as [NSView] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    var rowCount: Int { list.arrangedSubviews.count }
    var titleText: String { let n = files.count; return "\(n) file\(n == 1 ? "" : "s") changed" }
    var showMoreTitle: String? { more.isHidden ? nil : more.title }
    var reviewButtonForTesting: FolioButton { allChanges }
    func toggleForTesting() { toggle() }
    var undoTitle: String? { undoButton.isHidden ? nil : undoButton.title }
    func undoForTesting() { undoTapped() }

    /// `undo`: set on the turn that can be undone or redone.
    func configure(files: [TurnFile], undo: TurnUndo? = nil, context: TranscriptContext) {
        self.files = files; self.undo = undo; ctx = context
        render()
    }

    private func render() {
        guard let context = ctx else { return }
        let c = context.style.chrome
        setAccessibilityLabel(titleText)
        list.arrangedSubviews.forEach { list.removeArrangedSubview($0); $0.removeFromSuperview() }
        let shown = expanded ? files : Array(files.prefix(Self.collapsedCount))
        for f in shown {
            let row = TurnFileRow()
            row.translatesAutoresizingMaskIntoConstraints = false
            let abs = f.path.hasPrefix("/") ? f.path : context.worktree + "/" + f.path
            if context.worktreeRemoved {
                // The file is gone from disk: open it from the kept history, or not at all.
                let prefix = context.worktree.hasSuffix("/") ? context.worktree : context.worktree + "/"
                let rel = abs.hasPrefix(prefix) ? String(abs.dropFirst(prefix.count)) : f.path
                row.onClick = context.onOpenHistoryFile.map { open in { open(rel) } }
            } else {
                row.onClick = { [weak self] in self?.ctx?.onOpenFile(abs, 1) }
            }
            row.toolTip = f.path
            let name = oneLineLabel(size: 14, weight: .medium, color: c.text)
            name.stringValue = (f.path as NSString).lastPathComponent
            let count = NSTextField(labelWithAttributedString: Self.counts(f, chrome: c))
            count.translatesAutoresizingMaskIntoConstraints = false
            count.setContentHuggingPriority(.required, for: .horizontal)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            for v in [name, count] as [NSView] { row.addSubview(v) }
            NSLayoutConstraint.activate([
                name.leadingAnchor.constraint(equalTo: row.leadingAnchor), name.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                count.trailingAnchor.constraint(equalTo: row.trailingAnchor), count.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                name.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: -8),
                row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            ])
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.button)
            row.setAccessibilityLabel("\(name.stringValue), \(count.stringValue)")
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        allChanges.isHidden = undo?.undone == true || (context.worktreeRemoved && context.onOpenHistoryFile == nil)
        filler.isHidden = !allChanges.isHidden
        list.alphaValue = undo?.undone == true ? 0.6 : 1
        undoButton.isHidden = undo == nil
        if let undo {
            undoButton.title = undo.undone ? "Redo Turn" : "Undo Turn"
            let n = undo.files.count
            undoButton.toolTip = (n == 1 ? "Puts 1 file back as it was " : "Puts \(n) files back as they were ")
                + (undo.undone ? "after this turn" : "before this turn. Files that Git ignores stay as they are.")
        }
        more.isHidden = files.count <= Self.collapsedCount
        more.attributedTitle = NSAttributedString(string: expanded ? "Show less" : "Show \(files.count - Self.collapsedCount) more",
                                                  attributes: [.font: UI.Font.ui(12.5), .foregroundColor: c.secondaryText])
    }

    /// `+8 −4`: added in meadow, removed in poppy; a file with neither counted says "edited".
    static func counts(_ f: TurnFile, chrome c: ChromeTheme) -> NSAttributedString {
        let font = UI.Font.ui(14, .semibold)
        let s = NSMutableAttributedString()
        if f.added > 0 { s.append(NSAttributedString(string: "+\(f.added)", attributes: [.font: font, .foregroundColor: c.meadow])) }
        if f.removed > 0 {
            if s.length > 0 { s.append(NSAttributedString(string: " ", attributes: [.font: font])) }
            s.append(NSAttributedString(string: "−\(f.removed)", attributes: [.font: font, .foregroundColor: c.poppy]))
        }
        if s.length == 0 { s.append(NSAttributedString(string: "edited", attributes: [.font: UI.Font.ui(13), .foregroundColor: c.mutedText])) }
        return s
    }

    @objc private func toggle() { expanded.toggle(); render() }
    @objc private func openReview() { ctx?.onReview() }
    @objc private func undoTapped() { ctx?.onUndo() }
}
