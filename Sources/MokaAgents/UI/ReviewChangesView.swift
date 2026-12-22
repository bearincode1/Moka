import AppKit
import MokaCore
import MokaGit
import MokaGitUI

/// The review of an agent session, laid out like an IDE code review: the changed files on the left, the selected file's
/// diff on the right, and a feedback line for the agent below.
/// Nothing is accepted by looking: a file leaves the review only through Keep (or Revert).
@MainActor public final class ReviewChangesView: ThemedView {
    public let sessionID: UUID
    private let manager: SessionManager
    public private(set) var files: [PendingReviewFile] = []
    /// The file whose diff is shown.
    public private(set) var selectedFile: PendingReviewFile?
    /// Opens a file (absolute path) in the editor at a line, one-based.
    public var onEdit: ((String, Int) -> Void)? { didSet { updateToolbar() } }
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

    private var loadToken = 0
    /// The file whose diff is on screen; nil while one loads or when it cannot be shown.
    private var shownPath: String?
    private var loaded = false

    // Header
    private let titleLabel = oneLineLabel(size: UI.Font.base, weight: .semibold, color: TX.text)   // heading face, set in build
    private let statLabel = oneLineLabel(size: UI.Font.body, color: TX.secondary)
    private let scopeLabel = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
    private var keepAllButton: RoastButton!
    private var maximizeButton: ToolbarIconButton!
    // File list
    private let listPane = ThemedView()
    private let list = ChangedFileList()
    private var split: PaneSplitView!
    // Diff
    private let revertButton: MokaCore.FolioIconButton
    private let keepButton: RoastButton
    private let diff: FileDiffView
    /// The line of the shown file the user selected, one-based: what feedback is about.
    private var selectedLine: Int?
    // Feedback
    private let feedback = NSTextField()
    private var feedbackSend: RoastButton!
    static let feedbackPlaceholder = "Ask the agent for a change (e.g. a.php:12 should validate input)…"

    public init(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        self.manager = manager; self.sessionID = sessionID
        revertButton = MokaCore.FolioIconButton(symbol: "arrow.uturn.backward", tip: "Revert File…", target: nil, action: nil)
        keepButton = RoastButton.folio("Keep", .primary, compact: true, target: nil, action: nil)
        diff = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "", language: .plain, settings: settings,
                            trailingItems: [revertButton, keepButton])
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
        list.setAccessibilityIdentifier("review-files")
        list.onSelect = { [weak self] i in
            guard let self, let file = self.file(i) else { return }
            Task { await self.select(file) }
        }
        list.onOpen = { [weak self] i in if let file = self?.file(i) { self?.edit(file) } }
        list.menuItems = { [weak self] in self?.menuItems($0) ?? [] }
        listPane.fill = { $0.panel }
        list.translatesAutoresizingMaskIntoConstraints = false
        listPane.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: listPane.topAnchor), list.bottomAnchor.constraint(equalTo: listPane.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: listPane.leadingAnchor), list.trailingAnchor.constraint(equalTo: listPane.trailingAnchor),
        ])

        // Diff of the selected file.
        revertButton.target = self; revertButton.action = #selector(revertSelected)
        keepButton.target = self; keepButton.action = #selector(keepSelected)
        keepButton.toolTip = "Accept this file and go to the next one"
        diff.onNavigatePastEnd = { [weak self] forward in Task { await self?.step(forward) } }
        diff.onHeadLineSelected = { [weak self] line in self?.selectedLine = line; self?.refreshComposerLock() }
        split = ReviewPanes.files(listPane, diff)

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
    }

    // MARK: Content

    /// Re-reads the host's lock: while it holds, the feedback line takes no text and Send is off.
    public func refreshComposerLock() {
        guard feedbackSend != nil else { return }
        let lock = composerLock(sessionID)
        feedback.isEnabled = lock == nil
        feedbackSend.isEnabled = lock == nil
        feedback.placeholderString = lock ?? selectedLine.map { "Ask the agent for a change at line \($0)…" } ?? Self.feedbackPlaceholder
    }

    /// What feedback is about: the file on show and, when the user selected one, its line.
    private var feedbackTarget: String? { selectedFile.map { f in selectedLine.map { "\(f.path):\($0)" } ?? f.path } }
    var feedbackTargetForTesting: String? { feedbackTarget }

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
        list.show([true, false].map { latest in
            ChangedFileGroup(title: latest ? "Last Turn" : "Earlier", files: sorted.filter { $0.isLastTurn == latest }.map(\.item))
        })
        titleLabel.stringValue = pending.isEmpty ? "Review" : "Review · \(pending.count) file\(pending.count == 1 ? "" : "s")"
        keepAllButton.isEnabled = !pending.isEmpty
        // Keep the file under review; when it left (kept, reverted), move on to the one that took its place.
        let next = selectedFile.flatMap { s in pending.first { $0.path == s.path } } ?? (sorted.isEmpty ? nil : sorted[min(previousIndex, sorted.count - 1)])
        if next != selectedFile || first || next == nil { Task { await select(next) } } else { syncTableSelection() }
    }

    /// Last-turn files first, then the earlier ones; by path within each group.
    private func ordered(_ list: [PendingReviewFile]) -> [PendingReviewFile] {
        list.filter(\.isLastTurn).sorted { $0.path < $1.path } + list.filter { !$0.isLastTurn }.sorted { $0.path < $1.path }
    }

    private func syncTableSelection() {
        list.select(selectedFile.flatMap { s in ordered(files).firstIndex { $0.path == s.path } })
    }

    /// The file at a position of the list.
    private func file(_ index: Int) -> PendingReviewFile? {
        let all = ordered(files)
        return all.indices.contains(index) ? all[index] : nil
    }

    /// Shows a file's diff (nil: the empty state). Returns once the diff, or the reason it is not shown, is on screen.
    private func select(_ file: PendingReviewFile?, atLastChange: Bool = false) async {
        loadToken += 1
        let token = loadToken
        // A new version of the file on show (the agent wrote it again): the reader keeps their place.
        let sameFile = file != nil && shownPath == file?.path
        shownPath = nil
        selectedLine = nil
        refreshComposerLock()
        selectedFile = file
        syncTableSelection()
        updateToolbar()
        guard let file else {
            diff.showMessage(files.isEmpty ? (record?.diffStat.map { $0.added + $0.removed > 0 } == true ? "Everything is reviewed." : "No changes yet.") : "Select a file to review.")
            return
        }
        let sides = await manager.reviewSides(sessionID, file: file)
        guard token == loadToken else { return }
        switch sides {
        case .text(let left, let right):
            let base = manager.hasKeptVersion(sessionID, path: file.path) ? "Last kept" : (record?.baseBranch ?? "Base")
            shownPath = file.path
            diff.show(title: file.path, leftTitle: file.change.kind == .added ? "\(base) · new file" : base + (file.change.oldPath.map { " · \($0)" } ?? ""),
                      left: left, rightTitle: file.change.kind == .deleted ? "Deleted" : "Current", right: right,
                      language: Language.detect(path: file.path), stats: file.stats, atLastChange: atLastChange, keepingPosition: sameFile)
        case .notShown(let reason):
            diff.showMessage(reason.message, title: file.path, stats: file.stats, canOpen: file.change.kind != .deleted)
        }
        updateToolbar()
    }

    private func updateToolbar() {
        keepButton.isEnabled = selectedFile != nil
        revertButton.isEnabled = selectedFile != nil
        diff.onOpenInEditor = onEdit == nil ? nil : { [weak self] line in
            if let self, let file = self.selectedFile { self.edit(file, line: line) }
        }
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
        maximizeButton.image = MokaCore.FolioIconButton.glyph(on ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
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
              let prompt = Self.feedbackPrompt(text, files: files, preferred: feedbackTarget) else { return }
        await manager.send(sessionID, prompt: prompt, attachments: [])
        onSend?(sessionID)
    }

    /// Opens a file in the editor: at `line`, else where the reader is when its diff is on show.
    public func edit(_ file: PendingReviewFile, line: Int? = nil) {
        guard let rec = record, file.change.kind != .deleted else { return }
        let here = file.path == shownPath ? diff.lineForEditor : nil
        onEdit?(URL(fileURLWithPath: rec.worktreePath).appendingPathComponent(file.path).path, line ?? here ?? 1)
    }

    // MARK: Toolbar targets

    @objc private func keepAllTapped() { Task { await keepAll() } }
    @objc private func closeTapped() { onClose?() }
    @objc private func toggleMaximized() { setMaximized(!isMaximized) }
    @objc private func toggleFileList() { listPane.isHidden.toggle(); split.panesChanged() }
    @objc private func keepSelected() { if let f = selectedFile { Task { await keep(f) } } }
    @objc private func revertSelected() { if let f = selectedFile { confirmRevert(f.change) } }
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

    private func menuItems(_ index: Int) -> [NSMenuItem] {
        guard let f = file(index) else { return [] }
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self; i.representedObject = f.path
            return i
        }
        var items = [item("Keep", #selector(keepClicked)), item("Open in Editor", #selector(editClicked)),
                     item("Revert…", #selector(revertClicked)), .separator(), item("Copy Path", #selector(copyPath))]
        if onEdit == nil || f.change.kind == .deleted { items.remove(at: 1) }
        return items
    }

    private func clicked(_ sender: NSMenuItem) -> PendingReviewFile? { files.first { $0.path == sender.representedObject as? String } }
    @objc private func keepClicked(_ sender: NSMenuItem) { if let f = clicked(sender) { Task { await keep(f) } } }
    @objc private func editClicked(_ sender: NSMenuItem) { if let f = clicked(sender) { edit(f) } }
    @objc private func revertClicked(_ sender: NSMenuItem) { if let f = clicked(sender) { confirmRevert(f.change) } }
    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let f = clicked(sender) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(f.path, forType: .string)
    }

    // MARK: Revert

    static func revertMessage(baseBranch: String, inPlace: Bool, toKept: Bool = false) -> String {
        "The file goes back to \(toKept ? "the version you last kept" : "its state on \(baseBranch)"). This cannot be undone."
            + (inPlace ? " This session works in your project folder, so this can also discard your own edits to the file." : "")
    }

    private func confirmRevert(_ c: SessionChange) {
        guard let rec = record, let window else { return }
        let a = NSAlert()
        a.messageText = "Revert \(c.path)?"
        a.informativeText = Self.revertMessage(baseBranch: rec.baseBranch, inPlace: manager.isInPlace(rec),
                                                 toKept: manager.hasKeptVersion(sessionID, path: c.path))
        a.addButton(withTitle: "Revert"); a.addButton(withTitle: "Cancel")
        a.beginInStyle(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            Task { await self?.revert(c) }
        }
    }

    /// Reverts one file to what the review compares it with: the version the user last kept, else the session base.
    /// Returns a description of what failed (nil on success); it is also shown to the user.
    @discardableResult
    public func revert(_ c: SessionChange) async -> String? {
        guard let rec = record, !c.path.components(separatedBy: "/").contains(where: { $0.isEmpty || $0 == ".." || $0 == "." || $0 == ".git" }),
              !(c.oldPath?.components(separatedBy: "/").contains(where: { $0 == ".." || $0 == ".git" }) ?? false) else { return nil }
        let failures: [String]
        if let kept = manager.keptVersion(sessionID, path: c.path) {
            do { try kept.write(root: rec.worktreePath, path: c.path); failures = [] } catch { failures = [error.localizedDescription] }
        } else {
            failures = await revertToBase(c, rec)
        }
        await manager.refreshReview(sessionID)
        await manager.refreshDiffStat(sessionID)
        reload()
        guard !failures.isEmpty else { return nil }
        let message = "Could not revert \(c.path):\n" + failures.joined(separator: "\n")
        if let window {
            let a = NSAlert(); a.messageText = "Revert failed"; a.informativeText = message; a.alertStyle = .warning
            a.beginInStyle(for: window)
        }
        return message
    }

    /// Puts back the session base's version of a file the user never kept. Returns what failed.
    private func revertToBase(_ c: SessionChange, _ rec: AgentSessionRecord) async -> [String] {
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
        return failures
    }
}

private extension PendingReviewFile {
    var item: ChangedFileItem {
        ChangedFileItem(path: path, oldPath: change.oldPath, change: .init(change.kind), stats: stats, warning: warning)
    }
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
