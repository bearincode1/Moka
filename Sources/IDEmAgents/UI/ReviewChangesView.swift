import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI

private final class ReviewClip: NSClipView { override var isFlipped: Bool { true } }
private final class ReviewStack: NSStackView { override var isFlipped: Bool { true } }

private final class ReviewButton: FlatButton {
    var perform: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        super.init(title: title, style: .secondary, size: .small, target: nil, action: nil)
        self.perform = action
        target = self; self.action = #selector(invoke)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func invoke() { perform?() }
}

/// Scrollable file disclosures beside the active conversation.
@MainActor public final class ReviewChangesView: NSView {
    public let sessionID: UUID
    private let manager: SessionManager
    private let settings: AppSettings
    public private(set) var files: [PendingReviewFile] = []
    public var onEdit: ((String) -> Void)? { didSet { rebuild() } }
    public var onFocusChange: ((Bool) -> Void)?
    private(set) var focusedFile: PendingReviewFile?
    private var focusedView: NSView?
    public var onClose: (() -> Void)?
    private var observer: SessionManager.ObserverToken?
    enum Tab: Int { case changes, files, info }
    private var tab = Tab.changes
    private let tabs = NSSegmentedControl(labels: ["Changes", "Files", "Info"], trackingMode: .selectOne, target: nil, action: nil)
    private var changesControls: [NSView] = []
    private let summary = NSTextField(labelWithString: "")
    private let feedback = NSTextField()
    private let cards = ReviewStack()
    private let scroll = NSScrollView()
    private var expanded = Set<String>()
    private var previews: [String: NSView] = [:]
    private var record: AgentSessionRecord? { manager.sessions.first { $0.id == sessionID } }

    public init(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        self.manager = manager; self.sessionID = sessionID; self.settings = settings
        super.init(frame: NSRect(x: 0, y: 0, width: 580, height: 600))
        let close = ReviewButton("Close") { [weak self] in self?.onClose?() }
        close.title = ""; close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close review"); close.isBordered = false; close.toolTip = "Close review"
        summary.font = .systemFont(ofSize: UI.Font.base, weight: .semibold)
        let scope = NSTextField(labelWithString: record.map { "\($0.baseBranch)  →  \($0.branch)" } ?? "")
        scope.font = .systemFont(ofSize: UI.Font.caption); scope.textColor = .secondaryLabelColor; scope.lineBreakMode = .byTruncatingMiddle
        let titles = NSStackView(views: [summary, scope]); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 3
        let keepAll = ReviewButton("Keep all") { [weak self] in Task { await self?.keepAll() } }
        keepAll.toolTip = "Keep every pending file"
        tabs.target = self; tabs.action = #selector(tabChanged); tabs.selectedSegment = 0
        let bar = NSStackView(views: [tabs, NSView(), keepAll, close])
        let header = NSStackView(views: [bar, titles]); header.orientation = .vertical; header.alignment = .leading
        bar.widthAnchor.constraint(equalTo: header.widthAnchor).isActive = true
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 8, right: 12)
        cards.orientation = .vertical; cards.alignment = .leading; cards.spacing = 6
        cards.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        scroll.contentView = ReviewClip()
        scroll.drawsBackground = false
        scroll.documentView = cards; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        feedback.placeholderString = "Feedback for the agent (e.g. src/app.php:12 should validate input)"
        feedback.target = self; feedback.action = #selector(feedbackEntered)
        let send = ReviewButton("Send Feedback") { [weak self] in self?.feedbackEntered() }
        let feedbackBar = NSStackView(views: [feedback, send]); feedbackBar.spacing = 8
        feedbackBar.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 10, right: 14)
        changesControls = [feedbackBar, keepAll]
        for v in [header, scroll, feedbackBar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        cards.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor), header.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: feedbackBar.topAnchor), feedbackBar.leadingAnchor.constraint(equalTo: leadingAnchor), feedbackBar.trailingAnchor.constraint(equalTo: trailingAnchor), feedbackBar.bottomAnchor.constraint(equalTo: bottomAnchor), scroll.topAnchor.constraint(equalTo: header.bottomAnchor), cards.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), cards.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), cards.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor)])
        observer = manager.addObserver { [weak self] id in if id == sessionID { self?.reload() } }
        reload(); rebuild()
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

    public func reload() {
        let pending = manager.pendingFiles(sessionID)
        guard files != pending else { if tab != .changes { rebuild() }; return }
        if let focusedFile, !pending.contains(focusedFile) { leaveFocus() }
        if files.isEmpty { expanded.formUnion(pending.prefix(3).map(\.path)) }
        files = pending; expanded.formIntersection(files.map(\.path)); rebuild()
    }

    private func rebuild() {
        cards.arrangedSubviews.forEach { cards.removeArrangedSubview($0); $0.removeFromSuperview() }
        previews.removeAll()
        for control in changesControls { control.isHidden = tab != .changes }
        if tab == .files { showFiles(); return }
        if tab == .info { showInfo(); return }
        summary.stringValue = files.isEmpty ? "Changes · No pending files" : "Changes · \(files.count) pending"
        for latest in [true, false] {
            let group = files.filter { $0.isLastTurn == latest }
            guard !group.isEmpty else { continue }
            let heading = NSTextField(labelWithString: latest ? "Last turn" : "Earlier · needs review")
            heading.font = .systemFont(ofSize: UI.Font.body, weight: .semibold)
            heading.textColor = .secondaryLabelColor
            cards.addArrangedSubview(heading)
            for file in group {
                let open = expanded.contains(file.path)
                let name = ReviewButton((open ? "▾ " : "▸ ") + (file.warning == nil ? "" : "⚠ ") + file.path) { [weak self] in
                    guard let self else { return }
                    if expanded.remove(file.path) == nil { expanded.insert(file.path) }; rebuild()
                }
                name.isBordered = false; name.alignment = .left; name.lineBreakMode = .byTruncatingMiddle
                name.toolTip = file.warning ?? "\(file.change.kind.rawValue.capitalized): \(file.path)"
                name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let edit = ReviewButton("Edit") { [weak self] in self?.edit(file) }
                edit.isEnabled = onEdit != nil && file.change.kind != .deleted
                let keep = ReviewButton("Keep") { [weak self] in Task { await self?.keep(file) } }
                let undo = ReviewButton("Revert") { [weak self] in self?.confirmRevert(file.change) }
                for (button, symbol, label) in [(edit, "pencil", "Edit file"), (undo, "arrow.uturn.backward", "Revert file")] {
                    button.title = ""; button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
                    button.toolTip = label; button.isBordered = false
                }
                keep.isBordered = false; keep.contentTintColor = .controlAccentColor
                name.font = .monospacedSystemFont(ofSize: UI.Font.body, weight: .medium)
                let nameText = NSMutableAttributedString(string: (open ? "▾ " : "▸ ") + (file.warning == nil ? "" : "⚠ "), attributes: [.font: name.font!, .foregroundColor: TX.secondary])
                nameText.append(FileChangeStyle.attributed(path: file.path, oldPath: file.change.oldPath, kind: file.change.kind, font: name.font!))
                name.attributedTitle = nameText
                let spacer = NSView()
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                let expand = ReviewButton("Expand") { [weak self] in Task { await self?.focus(file) } }
                expand.toolTip = "View side-by-side diff in the full editor area"; expand.isBordered = false
                let row = NSStackView(views: [name, spacer, expand, edit, undo, keep]); row.spacing = 8
                row.distribution = .fill
                name.setContentHuggingPriority(.defaultLow, for: .horizontal)
                addRow(row)
                if open {
                    let holder = NSView(); addRow(holder); previews[file.path] = holder

                    Task { [weak self, weak holder] in
                        guard let self, let holder else { return }
                        let sides = await manager.reviewSides(sessionID, file: file)
                        guard previews[file.path] === holder else { return }
                        let content: NSView
                        switch sides {
                        case .text(let left, let right): content = InlinePatchView(left: left, right: right, fontSize: settings.fontSize)
                        case .notShown(let reason):
                            let note = NSTextField(labelWithString: reason.message)
                            note.font = .systemFont(ofSize: UI.Font.body); note.textColor = .secondaryLabelColor
                            note.setAccessibilityIdentifier("review-not-shown")
                            content = note
                        }
                        content.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(content)
                        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: holder.leadingAnchor), content.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor), content.topAnchor.constraint(equalTo: holder.topAnchor), content.bottomAnchor.constraint(equalTo: holder.bottomAnchor)])
                    }
                }
            }
        }
    }

    @objc private func tabChanged() { selectTab(Tab(rawValue: tabs.selectedSegment) ?? .changes) }

    func selectTab(_ next: Tab) {
        guard tab != next else { return }
        tab = next; tabs.selectedSegment = next.rawValue; rebuild()
        scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func note(_ text: String, heading: Bool = false) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: heading ? 12 : 13, weight: heading ? .semibold : .regular)
        label.textColor = heading ? .secondaryLabelColor : .labelColor
        label.isSelectable = true; addRow(label)
    }

    private func showFiles() {
        let paths = manager.artifactPaths(sessionID)
        summary.stringValue = "Session files · \(paths.count)"
        guard let rec = record, !paths.isEmpty else { note("No files recorded for this session yet."); return }
        let root = URL(fileURLWithPath: rec.worktreePath).resolvingSymlinksInPath().standardizedFileURL.path
        let pending = Set(files.map(\.path))
        for path in paths {
            let url = URL(fileURLWithPath: root).appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
            var directory: ObjCBool = false
            let available = !rec.worktreeRemoved && url.path.hasPrefix(root + "/") && FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
            let button = ReviewButton(path) { [weak self] in self?.onEdit?(url.path) }
            if let change = files.first(where: { $0.path == path })?.change {
                button.attributedTitle = FileChangeStyle.attributed(path: path, oldPath: change.oldPath, kind: change.kind, font: .systemFont(ofSize: UI.Font.base))
            }
            button.isBordered = false; button.alignment = .left; button.lineBreakMode = .byTruncatingMiddle
            button.toolTip = path; button.isEnabled = available && onEdit != nil
            let state = NSTextField(labelWithString: !available ? "Unavailable" : pending.contains(path) ? "Pending" : "Kept")
            state.textColor = .secondaryLabelColor; state.font = .systemFont(ofSize: UI.Font.caption)
            addRow(NSStackView(views: [button, NSView(), state]))
        }
    }

    private func showInfo() {
        guard let rec = record else { return }
        summary.stringValue = rec.title
        let items = manager.transcript(sessionID).items
        let turns = items.reduce(0) { count, item in if case .user = item { return count + 1 }; return count }
        let seconds = max(0, Int(rec.lastActivity.timeIntervalSince(rec.createdAt)))
        note("Session", heading: true)
        note("\(manager.profile(rec.profileID)?.name ?? rec.profileID) · \(SessionFormat.statusText(rec.status))")
        note("\(turns) prompt(s) · \(seconds / 60)m \(seconds % 60)s from start to last activity")
        note(rec.worktreePath)
        note("Latest agent response", heading: true)
        note(items.reversed().compactMap { if case .agent(_, let text) = $0 { return text }; return nil }.first ?? "No agent response yet.")
        note("Latest plan", heading: true)
        if let plan = items.reversed().compactMap({ item -> [(content: String, status: String)]? in if case .plan(_, let entries) = item { return entries }; return nil }).first, !plan.isEmpty {
            for entry in plan { note("\(entry.status) · \(entry.content)") }
        } else { note("The agent has not provided a plan.") }
    }

    private func addRow(_ row: NSView) {
        cards.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: cards.widthAnchor, constant: -28).isActive = true
    }

    public func open(_ file: PendingReviewFile) async {
        guard files.contains(file) else { return }
        selectTab(.changes)
        if focusedFile != nil { await focus(file); return }
        if expanded.insert(file.path).inserted { rebuild() }
        layoutSubtreeIfNeeded()
        if let preview = previews[file.path] { cards.scrollToVisible(preview.frame.insetBy(dx: 0, dy: -30)) }
    }

    func focus(_ file: PendingReviewFile) async {
        let sides = await manager.reviewSides(sessionID, file: file)
        guard case .text(let left, let right) = sides, files.contains(file) else {
            // Binary, too large or stale: stay in the list and show the reason inline.
            if files.contains(file), expanded.insert(file.path).inserted { rebuild() }
            return
        }
        focusedFile = file
        focusedView?.removeFromSuperview()
        let diff = FileDiffView(title: file.path, leftTitle: "Review baseline", left: left, rightTitle: "Current", right: right,
                                language: Language.detect(path: file.path), settings: settings)
        let back = ReviewButton("‹ Back to review") { [weak self] in self?.leaveFocus() }
        let keep = ReviewButton("Keep file") { [weak self] in Task { await self?.keep(file) } }
        let bar = NSStackView(views: [back, NSView(), keep]); bar.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        let surface = NSView()
        subviews.forEach { $0.isHidden = true }
        surface.translatesAutoresizingMaskIntoConstraints = false; addSubview(surface)
        NSLayoutConstraint.activate([surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor), surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor)])
        for v in [bar, diff] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; surface.addSubview(v) }
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: surface.leadingAnchor), bar.trailingAnchor.constraint(equalTo: surface.trailingAnchor), bar.topAnchor.constraint(equalTo: surface.topAnchor), diff.topAnchor.constraint(equalTo: bar.bottomAnchor), diff.leadingAnchor.constraint(equalTo: surface.leadingAnchor), diff.trailingAnchor.constraint(equalTo: surface.trailingAnchor), diff.bottomAnchor.constraint(equalTo: surface.bottomAnchor)])
        focusedView = surface; onFocusChange?(true)
    }

    func leaveFocus() {
        focusedFile = nil; focusedView?.removeFromSuperview(); focusedView = nil
        subviews.forEach { $0.isHidden = false }; onFocusChange?(false)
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
        let preferred = focusedFile?.path ?? files.first(where: { expanded.contains($0.path) })?.path
        guard let prompt = Self.feedbackPrompt(text, files: files, preferred: preferred) else { return }
        await manager.send(sessionID, prompt: prompt, attachments: [])
    }

    @objc private func feedbackEntered() {
        let text = feedback.stringValue
        feedback.stringValue = ""
        Task { await sendFeedback(text) }
    }

    public func edit(_ file: PendingReviewFile) {
        guard let rec = record, file.change.kind != .deleted else { return }
        onEdit?(URL(fileURLWithPath: rec.worktreePath).appendingPathComponent(file.path).path)
    }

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
