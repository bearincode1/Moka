import AppKit
import MokaCore
import MokaEditor
import MokaGit
import MokaGitUI

/// Above an editor whose file has conflicts: which one the caret is at, the ways to settle it and, once none is left,
/// Mark as Resolved. The text is changed in the editor itself, so undoing, typing and saving are the usual ones.
@MainActor final class MergeConflictBar: EditorNoticeBar {
    var onStep: ((_ forward: Bool) -> Void)?
    var onTake: ((ConflictText.Side) -> Void)?
    var onCompare: (() -> Void)?
    var onResolved: (() -> Void)?
    private let previous = FolioIconButton(symbol: "arrow.up", tip: "Previous Conflict", target: nil, action: #selector(previousTapped))
    private let next = FolioIconButton(symbol: "arrow.down", tip: "Next Conflict", target: nil, action: #selector(nextTapped))
    let compare = FolioIconButton(symbol: "rectangle.split.2x1", tip: "Show Both Versions", target: nil, action: #selector(compareTapped))
    let ours = FlatButton(title: "Take Yours", style: .secondary, size: .small, target: nil, action: #selector(oursTapped))
    let theirs = FlatButton(title: "Take Theirs", style: .secondary, size: .small, target: nil, action: #selector(theirsTapped))
    let both = FlatButton(title: "Take Both", style: .secondary, size: .small, target: nil, action: #selector(bothTapped))
    let resolved = FlatButton(title: "Mark as Resolved", style: .primary, size: .small, target: nil, action: #selector(resolvedTapped))

    init() { super.init(symbol: "exclamationmark.triangle", tint: UI.Status.warning, buttons: [previous, next, compare, ours, theirs, both, resolved]) }
    required init?(coder: NSCoder) { fatalError() }

    /// `at`: which of the conflicts, from 0. `sides`: whose they are, in the order of the text.
    func show(_ conflicts: [ConflictText], at: Int, sides: (ours: String, theirs: String)) {
        let left = !conflicts.isEmpty
        for b in [previous, next, compare, ours, theirs, both] as [NSButton] { b.isHidden = !left }
        previous.isEnabled = conflicts.count > 1; next.isEnabled = conflicts.count > 1
        resolved.isHidden = left
        guard conflicts.indices.contains(at) else {
            return say("No conflicts left in this file.", more: "Mark it as resolved to put it in the commit.")
        }
        let c = conflicts[at]
        ours.title = "Take \(sides.ours)"; theirs.title = "Take \(sides.theirs)"
        ours.toolTip = c.oursName.isEmpty ? nil : c.oursName; theirs.toolTip = c.theirsName.isEmpty ? nil : c.theirsName
        both.toolTip = "\(sides.ours), then \(sides.theirs.lowercased())"
        say("Conflict \(at + 1) of \(conflicts.count)", more: "\(sides.ours): \(c.oursName). \(sides.theirs): \(c.theirsName).")
    }

    @objc private func previousTapped() { onStep?(false) }
    @objc private func nextTapped() { onStep?(true) }
    @objc private func oursTapped() { onTake?(.ours) }
    @objc private func theirsTapped() { onTake?(.theirs) }
    @objc private func bothTapped() { onTake?(.both) }
    @objc private func compareTapped() { onCompare?() }
    @objc private func resolvedTapped() { onResolved?() }
}

/// The bar and, under it, both versions of the file next to each other; the editor below has the result. The edge
/// between them moves.
@MainActor final class MergeConflictSection: NSView {
    let bar = MergeConflictBar()
    private(set) var compared: FileDiffView?
    private let grip = SectionGrip()
    private var height: NSLayoutConstraint!
    /// The path on show; another one starts at its first conflict.
    var path: String?
    /// What both versions were last made from: the same again leaves them where the reader has them.
    var compares: (text: String, conflict: Int)?

    private static let showsKey = "Moka.conflictsShowBoth", heightKey = "Moka.conflictsBothHeight"
    static var showsBoth: Bool {
        get { UserDefaults.standard.object(forKey: showsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: showsKey) }
    }
    private static var comparedHeight: CGFloat {
        get { let h = UserDefaults.standard.double(forKey: heightKey); return h > 0 ? h : 260 }
        set { UserDefaults.standard.set(newValue, forKey: heightKey) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .init(900)   // the editor keeps some room in a low window
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            height, bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.heightAnchor.constraint(equalToConstant: EditorNoticeBar.height),
        ])
        isHidden = true
        grip.onDrag = { [weak self] by in
            guard let self, self.compared != nil else { return }
            Self.comparedHeight = max(90, min(Self.comparedHeight + by, max(90, (self.superview?.bounds.height ?? 600) - 160)))
            self.fit()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func fit() { height.constant = isHidden ? 0 : EditorNoticeBar.height + (compared == nil ? 0 : Self.comparedHeight) }

    func hide() {
        guard !isHidden else { return }
        isHidden = true
        path = nil
        compare(nil, settings: nil)
    }

    func show() { isHidden = false; fit() }

    /// Both versions of a text with conflicts, everything settled already the same in both; nil takes them away.
    func compare(_ versions: (ours: (String, String), theirs: (String, String), language: Language)?, settings: AppSettings?) {
        defer { fit() }
        bar.compare.state = versions == nil ? .off : .on
        guard let v = versions, let settings else {
            compared?.removeFromSuperview(); grip.removeFromSuperview()
            compared = nil
            compares = nil
            return
        }
        if let compared {
            return compared.show(title: "", leftTitle: v.ours.0, left: v.ours.1, rightTitle: v.theirs.0, right: v.theirs.1, language: v.language, keepingPosition: true)
        }
        let view = FileDiffView(title: "", leftTitle: v.ours.0, left: v.ours.1, rightTitle: v.theirs.0, right: v.theirs.1,
                                language: v.language, settings: settings, showsToolbar: false, mode: .sideBySide)
        compared = view
        for w in [view, grip] as [NSView] { w.translatesAutoresizingMaskIntoConstraints = false; addSubview(w) }
        let bottom = view.bottomAnchor.constraint(equalTo: grip.topAnchor)
        bottom.priority = .init(900)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: bar.bottomAnchor), bottom,
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            grip.leadingAnchor.constraint(equalTo: leadingAnchor), grip.trailingAnchor.constraint(equalTo: trailingAnchor),
            grip.bottomAnchor.constraint(equalTo: bottomAnchor), grip.heightAnchor.constraint(equalToConstant: 6),
        ])
    }
}

/// The edge between both versions and the editor.
@MainActor private final class SectionGrip: ThemedView {
    var onDrag: ((CGFloat) -> Void)?
    init() { super.init(frame: .zero); fill = { $0.editor }; bottomBorder = true }
    required init?(coder: NSCoder) { fatalError() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) { onDrag?(event.deltaY) }
}

extension ProjectWindowController {
    private func hasConflicts(_ doc: Document) -> Bool { current?.gitStatus?.files[relativePath(of: doc)] == .conflicted }

    /// Shows or hides the conflict bar above each editor, for the file it has in front.
    func updateConflictBars() {
        guard let current else { return }
        if let side = sideEditor {
            showConflicts(of: current.activeDocument, editor: current.activeDocument?.editor, in: side.area)
        } else {
            for (pane, area) in editorAreas {
                let doc = current.panes.selected(in: pane).flatMap(current.document(for:))
                showConflicts(of: doc, editor: doc?.view(inPane: pane), in: area)
            }
        }
    }

    private func showConflicts(of doc: Document?, editor: CodeEditorView?, in area: EditorArea) {
        let section = area.conflicts
        guard let doc, let editor, hasConflicts(doc) else {
            doc?.allEditors.forEach { $0.lineTints = [] }
            return section.hide()
        }
        let text = doc.text, found = ConflictText.conflicts(in: text), sides = GitOperation.sides(during: current.gitOperation)
        doc.allEditors.forEach { $0.lineTints = Self.tints(found) }
        let arrives = section.path != doc.path
        if arrives {
            section.path = doc.path
            section.compare(nil, settings: nil)
            if let first = found.first { reveal(first, in: editor) }
        }
        let at = Self.conflict(found, atOffset: editor.selectedRange.location)
        section.bar.show(found, at: at, sides: sides)
        section.show()
        if found.isEmpty || !MergeConflictSection.showsBoth {
            section.compare(nil, settings: nil)
        } else if section.compares.map({ $0.text != text || $0.conflict != at }) ?? true {
            section.compare((ours: (sides.ours, ConflictText.side(.ours, of: text)), theirs: (sides.theirs, ConflictText.side(.theirs, of: text)),
                             language: doc.language), settings: settings)
            section.compared?.reveal(newLine: Self.line(of: at, in: found))
            section.compares = (text, at)
        }
        if arrives, let first = found.first {   // again: both versions took their room from the editor
            area.layoutSubtreeIfNeeded()
            reveal(first, in: editor)
        }
        section.bar.onStep = { [weak self, weak doc, weak editor] forward in
            guard let self, let doc, let editor else { return }
            let all = ConflictText.conflicts(in: doc.text)
            guard !all.isEmpty else { return }
            let now = Self.conflict(all, atOffset: editor.selectedRange.location)
            self.reveal(all[(now + (forward ? 1 : all.count - 1)) % all.count], in: editor)
            self.updateConflictBars()
        }
        section.bar.onTake = { [weak self, weak doc, weak editor] in
            if let doc, let editor { self?.take($0, of: doc, in: editor) }
        }
        section.bar.onCompare = { [weak self] in
            MergeConflictSection.showsBoth.toggle()
            self?.updateConflictBars()
        }
        section.bar.onResolved = { [weak self, weak doc] in if let doc { Task { await self?.markResolved(doc) } } }
    }

    /// The conflict the caret is in, else the next one, else the last.
    static func conflict(_ all: [ConflictText], atOffset offset: Int) -> Int {
        all.firstIndex { NSMaxRange($0.range) > offset } ?? max(0, all.count - 1)
    }

    /// Where a conflict starts, from 1, in the text with their version of all of them.
    static func line(of at: Int, in all: [ConflictText]) -> Int {
        guard all.indices.contains(at) else { return 1 }
        return all[at].lines.lowerBound + 1 - all[..<at].reduce(0) { $0 + $1.lines.count - $1.theirsLines.count }
    }

    private static func tints(_ all: [ConflictText]) -> [CodeEditorView.LineTint] {
        let ours = UI.dynamic { $0.meadow.withAlphaComponent(0.13) }, theirs = UI.dynamic { $0.lagoon.withAlphaComponent(0.13) }
        let marks = UI.dynamic { $0.tangerine.withAlphaComponent(0.18) }
        return all.flatMap { [.init(lines: $0.lines, color: marks, except: [$0.oursLines, $0.theirsLines]), .init(lines: $0.oursLines, color: ours), .init(lines: $0.theirsLines, color: theirs)] }
    }

    private func reveal(_ c: ConflictText, in editor: CodeEditorView) {
        let place = TextPosition(line: c.lines.lowerBound, character: 0)
        editor.reveal(TextRange(start: place, end: place), select: true)
    }

    private func take(_ side: ConflictText.Side, of doc: Document, in editor: CodeEditorView) {
        let all = ConflictText.conflicts(in: doc.text)
        guard !all.isEmpty else { return }
        let c = all[Self.conflict(all, atOffset: editor.selectedRange.location)], text = c.text(taking: side)
        let tv = editor.textView
        guard tv.shouldChangeText(in: c.range, replacementString: text) else { return }
        tv.textStorage?.replaceCharacters(in: c.range, with: NSAttributedString(string: text, attributes: tv.typingAttributes))
        tv.didChangeText()
        tv.setSelectedRange(NSRange(location: c.range.location, length: 0))
        let left = ConflictText.conflicts(in: doc.text)
        if !left.isEmpty { reveal(left[Self.conflict(left, atOffset: c.range.location)], in: editor) }
        updateConflictBars()
    }

    /// After typing or moving the caret in a file with conflicts, once it pauses.
    func conflictTextChanged(_ doc: Document) {
        guard hasConflicts(doc) else { return }
        conflictTask?.cancel()
        conflictTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { self?.updateConflictBars() }
        }
    }

    /// Saves the file and puts it in the index, which is how Git knows. Then the next file with conflicts opens, or, when
    /// it was the last, the Commit tab, which can go on with the merge.
    func markResolved(_ doc: Document) async {
        if doc.isDirty { save(doc) }
        guard !doc.isDirty else { return }   // it could not be saved, and says so
        let ops = GitOperations(root: current.path), root = current.path
        do { try await ops.stage([relativePath(of: doc)]) } catch { NSAlert(error: error).runInStyle(); return }
        let left = ((try? await ops.status()) ?? []).filter(\.isConflicted)
        guard current?.path == root else { return }
        current.gitStatus?.files[relativePath(of: doc)] = .modified
        updateConflictBars()
        refreshGitStatus()
        gitPanel?.refresh()
        if let next = left.map({ root + "/" + $0.path }).first(where: { !ConflictText.conflicts(in: (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "").isEmpty }) {
            openConflicts(next)
        } else {
            showTool(.git)
            gitPanel?.showCommitTab()
        }
    }

    /// Opens a file from the Commit tab at its first conflict.
    func openConflicts(_ path: String) {
        openFile(path)
        let path = canonicalPath(path)
        guard let doc = current.document(for: path) else { return }
        // The list may know of the conflict before the window's own look at the repository.
        current.gitStatus?.files[relativePath(of: doc)] = .conflicted
        updateConflictBars()
    }

    // MARK: History

    /// The commits that changed a file, in the Git tool's Log.
    func showHistory(ofFile path: String) {
        guard repository != nil else { return }
        showTool(.git)
        gitPanel?.showHistory(of: path)
    }

    @objc func showFileHistory(_ sender: Any?) { if let doc = current?.activeDocument { showHistory(ofFile: doc.path) } }
}
