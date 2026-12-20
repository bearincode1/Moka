import AppKit
import MokaCore
import MokaGit
import MokaGitUI

/// The review of an agent session, laid out like an IDE code review: the changed files on the left, the selected file's
/// diff (side by side or unified, highlighted, with line numbers) on the right, and a feedback line for the agent below.
/// Nothing is accepted by looking: a file leaves the review only through Keep (or Revert).
@MainActor public final class ReviewChangesView: ThemedView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    public let sessionID: UUID
    private let manager: SessionManager
    private let settings: AppSettings
    public private(set) var files: [PendingReviewFile] = []
    /// The file whose diff is shown.
    public private(set) var selectedFile: PendingReviewFile?
    public var onEdit: ((String) -> Void)? { didSet { updateToolbar() } }
    public var onClose: (() -> Void)?
    /// The review takes the whole workspace (true) or sits beside the conversation (false).
    public var onMaximizeChange: ((Bool) -> Void)?
    /// Why the user cannot message the session now (the feedback line shows it instead of taking text), or nil. Re-read
    /// on every session change and on `refreshComposerLock()`, as the conversation's composer does.
    public var composerLock: (UUID) -> String? = { _ in nil } { didSet { refreshComposerLock() } }
    /// The user sent feedback to the session.
    public var onSend: ((UUID) -> Void)?
    public private(set) var isMaximized = false
    private var observer: SessionManager.ObserverToken?
    private var reviewRevision: Int?
    private lazy var changeThrottle = SessionChangeThrottle { [weak self] _ in self?.reload() }
    private var record: AgentSessionRecord? { manager.sessions.first { $0.id == sessionID } }

    private enum Item: Equatable { case heading(String, Int), file(PendingReviewFile) }
    private var items: [Item] = []
    private var loadToken = 0
    private var selecting = false
    private var loaded = false

    // Header
    private let titleLabel = oneLineLabel(size: UI.Font.base, weight: .semibold, color: TX.text)   // heading face, set in build
    private let statLabel = oneLineLabel(size: UI.Font.body, color: TX.secondary)
    private let scopeLabel = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
    private var keepAllButton: RoastButton!
    private var maximizeButton: ToolbarIconButton!
    // File list
    private let listPane = ThemedView()
    private let table = NSTableView()
    // Diff
    private let pathLabel = oneLineLabel(size: UI.Font.body, weight: .medium, color: TX.text)
    private let pathIcon = NSImageView()
    private let countLabel = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    private var diffActions: [NSControl] = []
    private var editButton: ToolbarIconButton!
    private var revertButton: ToolbarIconButton!
    private var modeButton: ToolbarIconButton!
    private var keepButton: RoastButton!
    private let diff: FileDiffView
    // Feedback
    private let feedback = NSTextField()
    private var feedbackSend: RoastButton!
    static let feedbackPlaceholder = "Ask the agent for a change (e.g. a.php:12 should validate input)…"

    public init(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        self.manager = manager; self.sessionID = sessionID; self.settings = settings
        diff = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "", language: .plain, settings: settings, showsToolbar: false)
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        fill = { $0.editor }
        build()
        observer = manager.addObserver { [weak self] id in
            guard let self, id == sessionID else { return }
            if self.reviewRevision != self.manager.reviewRevision(id) {
                self.changeThrottle.cancel(id)
                self.reload()
            } else {
                self.changeThrottle.submit(id)
            }
        }
        reload()
    }
    public required init?(coder: NSCoder) { fatalError() }
    deinit { MainActor.assumeIsolated { if let observer { manager.removeObserver(observer) } } }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            await manager.refreshReview(sessionID)
            reload()
        }
    }

    // MARK: Building

    private func icon(_ symbol: String, _ tip: String, _ action: Selector) -> ToolbarIconButton {
        ToolbarIconButton(symbol: symbol, tip: tip, target: self, action: action)
    }

    private func bar(_ left: [NSView], _ right: [NSView], height: CGFloat, fill: @escaping (ChromeTheme) -> NSColor,
                     top: Bool = false, bottom: Bool = true) -> ThemedView {
        let v = ThemedView()
        v.fill = fill; v.bottomBorder = bottom; v.topBorder = top
        let l = NSStackView(views: left), r = NSStackView(views: right)
        for s in [l, r] {
            s.orientation = .horizontal; s.spacing = UI.Space.xs; s.alignment = .centerY
            s.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(s)
        }
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        r.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            v.heightAnchor.constraint(equalToConstant: height),
            l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: UI.Space.s), l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            r.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -UI.Space.s), r.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: r.leadingAnchor, constant: -UI.Space.s),
        ])
        return v
    }

    private func separator() -> NSView {
        let s = ThemedView(); s.fill = { $0.selected }
        s.translatesAutoresizingMaskIntoConstraints = false
        s.widthAnchor.constraint(equalToConstant: 1).isActive = true
        s.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return s
    }

    private func build() {
        // Header: what is reviewed, and the actions on the whole review.
        titleLabel.stringValue = "Review"
        scopeLabel.stringValue = record.map { "\($0.baseBranch)  →  \($0.branch)" } ?? ""
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        let titles = NSStackView(views: [titleLabel, statLabel, scopeLabel]); titles.spacing = UI.Space.s; titles.alignment = .firstBaseline
        titleLabel.font = UI.Font.heading(17)
        keepAllButton = RoastButton.folio("Keep All", .secondary, compact: true, target: self, action: #selector(keepAllTapped))
        keepAllButton.toolTip = "Keep every pending file"
        let toggleList = icon("sidebar.left", "Show / Hide Changed Files", #selector(toggleFileList))
        maximizeButton = icon("arrow.up.left.and.arrow.down.right", "Maximize Review", #selector(toggleMaximized))
        let close = icon("xmark", "Close Review", #selector(closeTapped))
        let header = bar([titles], [keepAllButton, separator(), toggleList, maximizeButton, close], height: 44, fill: { $0.panel })

        // Changed files.
        let column = NSTableColumn(identifier: .init("file"))
        table.addTableColumn(column)
        table.headerView = nil
        UIStyle.styleTable(table)
        table.selectionHighlightStyle = .regular
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(editSelected)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityIdentifier("review-files")
        let menu = NSMenu(); menu.delegate = self; table.menu = menu
        let listScroll = NSScrollView()
        listScroll.documentView = table; listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listPane.fill = { $0.panel }
        listPane.addSubview(listScroll)
        NSLayoutConstraint.activate([
            listScroll.topAnchor.constraint(equalTo: listPane.topAnchor, constant: UI.Space.xs), listScroll.bottomAnchor.constraint(equalTo: listPane.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: listPane.leadingAnchor), listScroll.trailingAnchor.constraint(equalTo: listPane.trailingAnchor),
        ])
        listPane.translatesAutoresizingMaskIntoConstraints = false
        listPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        let preferred = listPane.widthAnchor.constraint(equalToConstant: 250); preferred.priority = .init(255); preferred.isActive = true

        // Diff of the selected file, with its own toolbar.
        let prev = icon("arrow.up", "Previous Difference (⇧F7)", #selector(previousChange))
        prev.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!); prev.keyEquivalentModifierMask = [.shift]
        let next = icon("arrow.down", "Next Difference (F7)", #selector(nextChange))
        next.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!); next.keyEquivalentModifierMask = []
        pathIcon.translatesAutoresizingMaskIntoConstraints = false
        pathIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        pathLabel.lineBreakMode = .byTruncatingMiddle
        modeButton = icon("rectangle.split.2x1", "Side-by-side / Unified Viewer", #selector(toggleMode))
        editButton = icon("pencil", "Edit File (double-click)", #selector(editSelected))
        revertButton = icon("arrow.uturn.backward", "Revert File…", #selector(revertSelected))
        keepButton = RoastButton.folio("Keep", .primary, compact: true, target: self, action: #selector(keepSelected))
        keepButton.toolTip = "Accept this file and go to the next one"
        diffActions = [prev, next, modeButton, editButton, revertButton, keepButton]
        let diffBar = bar([prev, next, countLabel, separator(), pathIcon, pathLabel],
                          [modeButton, editButton, revertButton, separator(), keepButton], height: 37, fill: { $0.editor })
        countLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        placeholder.font = UI.Font.ui(UI.Font.base); placeholder.textColor = TX.secondary; placeholder.alignment = .center
        placeholder.setAccessibilityIdentifier("review-not-shown")
        diff.onStatusChange = { [weak self] in self?.countLabel.stringValue = $0 }
        diff.onNavigatePastEnd = { [weak self] forward in Task { await self?.step(forward) } }
        let diffPane = ThemedView(); diffPane.fill = { $0.editor }
        for v in [diffBar, diff, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; diffPane.addSubview(v) }
        NSLayoutConstraint.activate([
            diffBar.topAnchor.constraint(equalTo: diffPane.topAnchor), diffBar.leadingAnchor.constraint(equalTo: diffPane.leadingAnchor),
            diffBar.trailingAnchor.constraint(equalTo: diffPane.trailingAnchor),
            diff.topAnchor.constraint(equalTo: diffBar.bottomAnchor), diff.bottomAnchor.constraint(equalTo: diffPane.bottomAnchor),
            diff.leadingAnchor.constraint(equalTo: diffPane.leadingAnchor), diff.trailingAnchor.constraint(equalTo: diffPane.trailingAnchor),
            placeholder.centerXAnchor.constraint(equalTo: diff.centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: diff.centerYAnchor),
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: diff.widthAnchor, constant: -40),
        ])
        diffPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true

        let split = ThemedSplitView()
        split.isVertical = true
        split.addArrangedSubview(listPane)
        split.addArrangedSubview(diffPane)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(250), forSubviewAt: 1)

        // Feedback for the agent.
        feedback.placeholderString = Self.feedbackPlaceholder
        feedback.isBordered = false; feedback.drawsBackground = false; feedback.focusRingType = .none
        feedback.font = UI.Font.ui(UI.Font.base)
        feedback.target = self; feedback.action = #selector(feedbackEntered)
        let box = FeedbackBox(field: feedback)
        let send = RoastButton.folio("Send", .secondary, compact: true, target: self, action: #selector(feedbackEntered))
        feedbackSend = send
        let feedbackBar = ThemedView(); feedbackBar.fill = { $0.panel }; feedbackBar.topBorder = true
        for v in [box, send] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; feedbackBar.addSubview(v) }
        NSLayoutConstraint.activate([
            feedbackBar.heightAnchor.constraint(equalToConstant: 52),
            box.leadingAnchor.constraint(equalTo: feedbackBar.leadingAnchor, constant: UI.Space.m), box.centerYAnchor.constraint(equalTo: feedbackBar.centerYAnchor),
            send.leadingAnchor.constraint(equalTo: box.trailingAnchor, constant: UI.Space.s), send.centerYAnchor.constraint(equalTo: feedbackBar.centerYAnchor),
            send.trailingAnchor.constraint(equalTo: feedbackBar.trailingAnchor, constant: -UI.Space.m),
        ])

        for v in [header, split, feedbackBar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: header.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.bottomAnchor.constraint(equalTo: feedbackBar.topAnchor),
            feedbackBar.leadingAnchor.constraint(equalTo: leadingAnchor), feedbackBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            feedbackBar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateModeButton()
    }

    // MARK: Content

    /// Re-reads the host's lock: while it holds, the feedback line takes no text and Send is off.
    public func refreshComposerLock() {
        guard feedbackSend != nil else { return }
        let lock = composerLock(sessionID)
        feedback.isEnabled = lock == nil
        feedbackSend.isEnabled = lock == nil
        feedback.placeholderString = lock ?? Self.feedbackPlaceholder
    }

    var feedbackLockForTesting: String? { feedback.isEnabled ? nil : feedback.placeholderString }

    public func reload() {
        reviewRevision = manager.reviewRevision(sessionID)
        refreshComposerLock()
        let pending = manager.pendingFiles(sessionID)
        if let r = record, let stat = r.diffStat, stat.added + stat.removed > 0 {
            statLabel.attributedStringValue = SessionRowView.diffString(stat)
        } else { statLabel.stringValue = "" }
        guard pending != files || !loaded else { return }
        let first = !loaded
        loaded = true
        let previousIndex = selectedFile.flatMap { s in ordered(files).firstIndex { $0.path == s.path } } ?? 0
        files = pending
        let sorted = ordered(pending)
        items = []
        for latest in [true, false] {
            let group = sorted.filter { $0.isLastTurn == latest }
            guard !group.isEmpty else { continue }
            items.append(.heading(latest ? "Last turn" : "Earlier", group.count))
            items += group.map { .file($0) }
        }
        titleLabel.stringValue = pending.isEmpty ? "Review" : "Review · \(pending.count) file\(pending.count == 1 ? "" : "s")"
        keepAllButton.isEnabled = !pending.isEmpty
        selecting = true; table.reloadData(); selecting = false
        // Keep the file under review; when it left (kept, reverted), move on to the one that took its place.
        let next = selectedFile.flatMap { s in pending.first { $0.path == s.path } } ?? (sorted.isEmpty ? nil : sorted[min(previousIndex, sorted.count - 1)])
        if next != selectedFile || first || next == nil { Task { await select(next) } } else { syncTableSelection() }
    }

    /// Last-turn files first, then the earlier ones; by path within each group.
    private func ordered(_ list: [PendingReviewFile]) -> [PendingReviewFile] {
        list.filter(\.isLastTurn).sorted { $0.path < $1.path } + list.filter { !$0.isLastTurn }.sorted { $0.path < $1.path }
    }

    private func syncTableSelection() {
        guard let s = selectedFile, let row = items.firstIndex(of: .file(s)) else { table.deselectAll(nil); return }
        selecting = true
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        selecting = false
    }

    /// Shows a file's diff (nil: the empty state). Returns once the diff, or the reason it is not shown, is on screen.
    private func select(_ file: PendingReviewFile?, atLastChange: Bool = false) async {
        loadToken += 1
        let token = loadToken
        selectedFile = file
        syncTableSelection()
        updateToolbar()
        guard let file else {
            showPlaceholder(files.isEmpty ? (record?.diffStat.map { $0.added + $0.removed > 0 } == true ? "Everything is reviewed." : "No changes yet.") : "Select a file to review.")
            return
        }
        let sides = await manager.reviewSides(sessionID, file: file)
        guard token == loadToken else { return }
        switch sides {
        case .text(let left, let right):
            let base = manager.hasKeptVersion(sessionID, path: file.path) ? "Last kept" : (record?.baseBranch ?? "Base")
            diff.show(title: file.path, leftTitle: file.change.kind == .added ? "\(base) · new file" : base + (file.change.oldPath.map { " · \($0)" } ?? ""),
                      left: left, rightTitle: file.change.kind == .deleted ? "Deleted" : "Current", right: right,
                      language: Language.detect(path: file.path), atLastChange: atLastChange)
            diff.isHidden = false; placeholder.isHidden = true
        case .notShown(let reason):
            showPlaceholder(reason.message)
        }
        updateToolbar()
    }

    private func showPlaceholder(_ text: String) {
        placeholder.stringValue = text
        placeholder.isHidden = false; diff.isHidden = true
        countLabel.stringValue = ""
    }

    private func updateToolbar() {
        guard let keepButton else { return }
        let file = selectedFile
        pathLabel.attributedStringValue = file.map {
            FileChangeStyle.attributed(path: $0.path, oldPath: $0.change.oldPath, kind: $0.change.kind, font: UI.Font.ui(UI.Font.body, .medium))
        } ?? NSAttributedString(string: "")
        pathLabel.toolTip = file?.warning.map { "⚠︎ \($0)" } ?? file?.path
        pathIcon.image = file.map { FileIcons.icon(for: $0.path, size: 14) }
        for c in diffActions { c.isEnabled = file != nil }
        editButton.isEnabled = file != nil && onEdit != nil && file?.change.kind != .deleted
        modeButton.isEnabled = true
        keepButton.isEnabled = file != nil
    }

    private func updateModeButton() {
        let side = diff.mode == .sideBySide
        modeButton.image = NSImage(systemSymbolName: side ? "rectangle.split.2x1" : "rectangle.grid.1x2", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
        modeButton.toolTip = side ? "Switch to Unified Viewer" : "Switch to Side-by-side Viewer"
    }

    // MARK: Public actions

    /// Shows a file's diff (from the session details or a transcript card).
    public func open(_ file: PendingReviewFile) async {
        guard files.contains(file) else { return }
        await select(file)
    }

    public func setMaximized(_ on: Bool) {
        guard on != isMaximized else { return }
        isMaximized = on
        maximizeButton.image = NSImage(systemSymbolName: on ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                       accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
        maximizeButton.toolTip = on ? "Restore Review (Esc)" : "Maximize Review"
        onMaximizeChange?(on)
    }

    public override func cancelOperation(_ sender: Any?) {
        if isMaximized { setMaximized(false) } else { super.cancelOperation(sender) }
    }

    public func keep(_ file: PendingReviewFile) async { await manager.keepFile(sessionID, file: file) }

    public func keepAll() async { await manager.keepAll(sessionID) }

    /// The prompt sent for feedback: references a file unless the text already names one.
    static func feedbackPrompt(_ text: String, files: [PendingReviewFile], preferred: String?) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if files.contains(where: { t.contains($0.path) }) { return t }
        if let p = preferred ?? (files.count == 1 ? files[0].path : nil) { return "\(p): \(t)" }
        return t
    }

    public func sendFeedback(_ text: String) async {
        guard composerLock(sessionID) == nil,
              let prompt = Self.feedbackPrompt(text, files: files, preferred: selectedFile?.path) else { return }
        await manager.send(sessionID, prompt: prompt, attachments: [])
        onSend?(sessionID)
    }

    public func edit(_ file: PendingReviewFile) {
        guard let rec = record, file.change.kind != .deleted else { return }
        onEdit?(URL(fileURLWithPath: rec.worktreePath).appendingPathComponent(file.path).path)
    }

    // MARK: Toolbar targets

    @objc private func keepAllTapped() { Task { await keepAll() } }
    @objc private func closeTapped() { onClose?() }
    @objc private func toggleMaximized() { setMaximized(!isMaximized) }
    @objc private func toggleFileList() { listPane.isHidden.toggle(); (listPane.superview as? NSSplitView)?.adjustSubviews() }
    @objc private func toggleMode() { diff.toggleMode(); updateModeButton() }
    @objc private func nextChange() { if diff.isHidden { Task { await step(true) } } else { diff.nextChange() } }
    @objc private func previousChange() { if diff.isHidden { Task { await step(false) } } else { diff.previousChange() } }
    @objc private func keepSelected() { if let f = selectedFile { Task { await keep(f) } } }
    @objc private func editSelected() { if let f = clickedOrSelected { edit(f) } }
    @objc private func revertSelected() { if let f = clickedOrSelected { confirmRevert(f.change) } }
    @objc private func feedbackEntered() {
        guard composerLock(sessionID) == nil else { return }
        let text = feedback.stringValue
        feedback.stringValue = ""
        Task { await sendFeedback(text) }
    }

    /// Next or previous file, landing on its first (or last) change: F7 runs through the whole review.
    private func step(_ forward: Bool) async {
        let list = ordered(files)
        guard !list.isEmpty else { return }
        let i = selectedFile.flatMap { s in list.firstIndex { $0.path == s.path } } ?? (forward ? -1 : list.count)
        let j = i + (forward ? 1 : -1)
        guard list.indices.contains(j) else { NSSound.beep(); return }
        await select(list[j], atLastChange: !forward)
    }

    // MARK: File list

    public func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .heading = items[row] { return row == 0 ? 24 : 32 }
        return UI.Control.row
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .file = items[row] { return true }
        return false
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch items[row] {
        case .heading(let title, let count):
            return ReviewHeadingCell(title: title, count: count)
        case .file(let f):
            return ReviewFileCell(file: f)
        }
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, table.selectedRow >= 0, case .file(let f) = items[table.selectedRow], f != selectedFile else { return }
        Task { await select(f) }
    }

    private var clickedOrSelected: PendingReviewFile? {
        if table.clickedRow >= 0, table.clickedRow < items.count, case .file(let f) = items[table.clickedRow] { return f }
        return selectedFile
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard table.clickedRow >= 0, table.clickedRow < items.count, case .file(let f) = items[table.clickedRow] else { return }
        let keep = NSMenuItem(title: "Keep", action: #selector(keepClicked), keyEquivalent: "")
        let edit = NSMenuItem(title: "Edit File", action: #selector(editSelected), keyEquivalent: "")
        edit.isEnabled = onEdit != nil && f.change.kind != .deleted
        let revert = NSMenuItem(title: "Revert…", action: #selector(revertSelected), keyEquivalent: "")
        let copy = NSMenuItem(title: "Copy Path", action: #selector(copyPath), keyEquivalent: "")
        for item in [keep, edit, revert] { item.target = self; menu.addItem(item) }
        menu.addItem(.separator())
        copy.target = self; menu.addItem(copy)
    }

    @objc private func keepClicked() { if let f = clickedOrSelected { Task { await keep(f) } } }
    @objc private func copyPath() {
        guard let f = clickedOrSelected else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(f.path, forType: .string)
    }

    // MARK: Revert

    static func revertMessage(baseBranch: String, inPlace: Bool) -> String {
        "The file goes back to its state on \(baseBranch). This cannot be undone."
            + (inPlace ? " This session works in your project folder, so this can also discard your own edits to the file." : "")
    }

    private func confirmRevert(_ c: SessionChange) {
        guard let rec = record, let window else { return }
        let a = NSAlert()
        a.messageText = "Revert \(c.path)?"
        a.informativeText = Self.revertMessage(baseBranch: rec.baseBranch, inPlace: manager.isInPlace(rec))
        a.addButton(withTitle: "Revert"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            Task { await self?.revert(c) }
        }
    }

    /// Reverts one file to the session base. Returns a description of what failed (nil on success); it is also shown to the user.
    @discardableResult
    public func revert(_ c: SessionChange) async -> String? {
        guard let rec = record, !c.path.components(separatedBy: "/").contains(where: { $0.isEmpty || $0 == ".." || $0 == "." || $0 == ".git" }),
              !(c.oldPath?.components(separatedBy: "/").contains(where: { $0 == ".." || $0 == ".git" }) ?? false) else { return nil }
        let ops = GitOperations(root: rec.worktreePath)
        let base = (try? await ops.run(["merge-base", rec.baseBranch, "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rec.baseBranch
        var failures: [String] = []
        func attempt(_ what: String, _ args: [String]) async {
            do { _ = try await ops.run(args) } catch { failures.append("\(what): \(error.localizedDescription)") }
        }
        func removeAdded(_ path: String) async {
            await attempt("remove \(path)", ["rm", "-f", "-q", "--ignore-unmatch", "--", path])
            let full = rec.worktreePath + "/" + path
            if FileManager.default.fileExists(atPath: full) || (try? FileManager.default.destinationOfSymbolicLink(atPath: full)) != nil {
                do { try FileManager.default.removeItem(atPath: full) } catch { failures.append("remove \(path): \(error.localizedDescription)") }
            }
        }
        switch c.kind {
        case .added:
            await removeAdded(c.path)
        case .renamed, .copied:
            // The new path was added by the session: remove it. A rename also moved the old file away: bring it back.
            await removeAdded(c.path)
            if c.kind == .renamed, let old = c.oldPath {
                await attempt("restore \(old)", ["checkout", base, "--", old])
                await attempt("unstage \(old)", ["reset", "-q", "--", old])
            }
        default:
            await attempt("restore \(c.path)", ["checkout", base, "--", c.path])
            await attempt("unstage \(c.path)", ["reset", "-q", "--", c.path])
        }
        await manager.refreshReview(sessionID)
        await manager.refreshDiffStat(sessionID)
        reload()
        guard !failures.isEmpty else { return nil }
        let message = "Could not revert \(c.path):\n" + failures.joined(separator: "\n")
        if let window {
            let a = NSAlert(); a.messageText = "Revert failed"; a.informativeText = message; a.alertStyle = .warning
            a.beginSheetModal(for: window) { _ in }
        }
        return message
    }
}

// MARK: - Cells

/// "LAST TURN  3": a group of the changed-files list.
@MainActor private final class ReviewHeadingCell: NSTableCellView {
    init(title: String, count: Int) {
        super.init(frame: .zero)
        let l = oneLineLabel(size: UI.Font.caption, weight: .semibold, color: TX.secondary)
        l.stringValue = title.uppercased()
        l.setAccessibilityLabel(title)
        let n = oneLineLabel(size: UI.Font.caption, color: TX.dim)
        n.stringValue = "\(count)"
        for v in [l, n] { addSubview(v) }
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.m), l.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            n.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: 6), n.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            n.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -UI.Space.s),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// File icon, name in its change colour, folder dimmed; a warning sign for a blocked file.
@MainActor private final class ReviewFileCell: NSTableCellView {
    init(file: PendingReviewFile) {
        super.init(frame: .zero)
        let icon = NSImageView(image: FileIcons.icon(for: file.path, size: 14))
        icon.translatesAutoresizingMaskIntoConstraints = false
        let name = oneLineLabel(size: UI.Font.base)
        let base = NSMutableAttributedString(attributedString: FileChangeStyle.attributed(
            path: (file.path as NSString).lastPathComponent, oldPath: nil, kind: file.change.kind, font: UI.Font.ui(UI.Font.base)))
        let dir = (file.path as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            base.append(NSAttributedString(string: "  " + dir, attributes: [.font: UI.Font.ui(UI.Font.caption), .foregroundColor: TX.dim]))
        }
        name.attributedStringValue = base
        name.lineBreakMode = .byTruncatingTail
        var views: [NSView] = [icon, name]
        if file.warning != nil {
            let warn = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning") ?? NSImage())
            warn.contentTintColor = UI.Status.warning
            warn.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            warn.translatesAutoresizingMaskIntoConstraints = false
            views.append(warn)
        }
        let row = NSStackView(views: views); row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 14),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.m + 2), row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -UI.Space.s),
        ])
        toolTip = file.warning.map { "\(file.path)\n⚠︎ \($0)" } ?? "\(file.change.kind.rawValue.capitalized): \(file.path)"
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// The feedback field as a Folio document box: paper fill, a hairline rim that turns accent while typing.
@MainActor private final class FeedbackBox: NSView {
    let field: NSTextField
    init(field: NSTextField) {
        self.field = field
        super.init(frame: .zero)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let editing = field.currentEditor() != nil && window?.firstResponder === field.currentEditor()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.large, yRadius: UI.Radius.large)
        t.document.setFill(); path.fill()
        (editing ? t.accent : t.hairline).setStroke(); path.lineWidth = 1; path.stroke()
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
