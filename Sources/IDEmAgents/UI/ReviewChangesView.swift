import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI

private final class ReviewClip: NSClipView { override var isFlipped: Bool { true } }
private final class ReviewStack: NSStackView { override var isFlipped: Bool { true } }

private final class ReviewButton: NSButton {
    var perform: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.title = title; self.perform = action
        bezelStyle = .rounded; controlSize = .small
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
    private var focusedFile: PendingReviewFile?
    private var focusedView: NSView?
    public var onClose: (() -> Void)?
    private var observer: SessionManager.ObserverToken?
    private let summary = NSTextField(labelWithString: "")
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
        summary.font = .systemFont(ofSize: 13, weight: .semibold)
        let scope = NSTextField(labelWithString: record.map { "\($0.baseBranch)  →  \($0.branch)" } ?? "")
        scope.font = .systemFont(ofSize: 11); scope.textColor = .secondaryLabelColor; scope.lineBreakMode = .byTruncatingMiddle
        let titles = NSStackView(views: [summary, scope]); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 3
        let bar = NSStackView(views: [titles, NSView(), close])
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 8, right: 12)
        cards.orientation = .vertical; cards.alignment = .leading; cards.spacing = 6
        cards.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        scroll.contentView = ReviewClip()
        scroll.drawsBackground = false
        scroll.documentView = cards; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        for v in [bar, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        cards.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor), scroll.topAnchor.constraint(equalTo: bar.bottomAnchor), cards.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), cards.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), cards.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor)])
        observer = manager.addObserver { [weak self] id in if id == sessionID { self?.reload() } }
        reload(); rebuild()
    }
    public required init?(coder: NSCoder) { fatalError() }
    deinit { MainActor.assumeIsolated { if let observer { manager.removeObserver(observer) } } }

    public func reload() {
        let pending = manager.pendingFiles(sessionID)
        guard files != pending else { return }
        if let focusedFile, !pending.contains(focusedFile) { leaveFocus() }
        if files.isEmpty { expanded.formUnion(pending.prefix(3).map(\.path)) }
        files = pending; expanded.formIntersection(files.map(\.path)); rebuild()
    }

    private func rebuild() {
        cards.arrangedSubviews.forEach { cards.removeArrangedSubview($0); $0.removeFromSuperview() }
        previews.removeAll()
        summary.stringValue = files.isEmpty ? "Changes · No pending files" : "Changes · \(files.count) pending"
        for latest in [true, false] {
            let group = files.filter { $0.isLastTurn == latest }
            guard !group.isEmpty else { continue }
            let heading = NSTextField(labelWithString: latest ? "Last turn" : "Earlier · needs review")
            heading.font = .systemFont(ofSize: 12, weight: .semibold)
            heading.textColor = .secondaryLabelColor
            cards.addArrangedSubview(heading)
            for file in group {
                let open = expanded.contains(file.path)
                let name = ReviewButton((open ? "▾ " : "▸ ") + file.path) { [weak self] in
                    guard let self else { return }
                    if expanded.remove(file.path) == nil { expanded.insert(file.path) }; rebuild()
                }
                name.isBordered = false; name.alignment = .left; name.lineBreakMode = .byTruncatingMiddle
                name.toolTip = "\(file.change.kind.rawValue.capitalized): \(file.path)"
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
                name.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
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
                        guard let self, let holder, let sides = await manager.reviewSides(sessionID, file: file), previews[file.path] === holder else { return }
                        let diff = InlinePatchView(left: sides.left, right: sides.right, fontSize: settings.fontSize)
                        diff.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(diff)
                        NSLayoutConstraint.activate([diff.leadingAnchor.constraint(equalTo: holder.leadingAnchor), diff.trailingAnchor.constraint(equalTo: holder.trailingAnchor), diff.topAnchor.constraint(equalTo: holder.topAnchor), diff.bottomAnchor.constraint(equalTo: holder.bottomAnchor)])
                    }
                }
            }
        }
    }

    private func addRow(_ row: NSView) {
        cards.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: cards.widthAnchor, constant: -28).isActive = true
    }

    public func open(_ file: PendingReviewFile) async {
        guard files.contains(file) else { return }
        if focusedFile != nil { await focus(file); return }
        if expanded.insert(file.path).inserted { rebuild() }
        layoutSubtreeIfNeeded()
        if let preview = previews[file.path] { cards.scrollToVisible(preview.frame.insetBy(dx: 0, dy: -30)) }
    }

    func focus(_ file: PendingReviewFile) async {
        focusedFile = file
        guard let sides = await manager.reviewSides(sessionID, file: file), files.contains(file), focusedFile == file else { return }
        focusedView?.removeFromSuperview()
        let diff = FileDiffView(title: file.path, leftTitle: "Review baseline", left: sides.left, rightTitle: "Current", right: sides.right,
                                language: Language.detect(path: file.path), settings: settings)
        let back = ReviewButton("‹ Back to review") { [weak self] in self?.leaveFocus() }
        let keep = ReviewButton("Keep file") { [weak self] in Task { await self?.keep(file) } }
        let bar = NSStackView(views: [back, NSView(), keep]); bar.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        let surface = NSView()
        subviews.forEach { $0.isHidden = true }
        surface.frame = bounds; surface.autoresizingMask = [.width, .height]; addSubview(surface)
        for v in [bar, diff] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; surface.addSubview(v) }
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: surface.leadingAnchor), bar.trailingAnchor.constraint(equalTo: surface.trailingAnchor), bar.topAnchor.constraint(equalTo: surface.topAnchor), diff.topAnchor.constraint(equalTo: bar.bottomAnchor), diff.leadingAnchor.constraint(equalTo: surface.leadingAnchor), diff.trailingAnchor.constraint(equalTo: surface.trailingAnchor), diff.bottomAnchor.constraint(equalTo: surface.bottomAnchor)])
        focusedView = surface; onFocusChange?(true)
    }

    func leaveFocus() {
        focusedFile = nil; focusedView?.removeFromSuperview(); focusedView = nil
        subviews.forEach { $0.isHidden = false }; onFocusChange?(false)
    }

    public func keep(_ file: PendingReviewFile) async { await manager.keepFile(sessionID, file: file) }

    public func edit(_ file: PendingReviewFile) {
        guard let rec = record, file.change.kind != .deleted else { return }
        onEdit?(URL(fileURLWithPath: rec.worktreePath).appendingPathComponent(file.path).path)
    }

    private func confirmRevert(_ c: SessionChange) {
        guard let rec = record, let window else { return }
        let a = NSAlert()
        a.messageText = "Revert \(c.path)?"
        a.informativeText = "The file goes back to its state on \(rec.baseBranch). This cannot be undone."
        a.addButton(withTitle: "Revert"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            Task { await self?.revert(c) }
        }
    }

    public func revert(_ c: SessionChange) async {
        guard let rec = record else { return }
        let ops = GitOperations(root: rec.worktreePath)
        let base = (try? await ops.run(["merge-base", rec.baseBranch, "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rec.baseBranch
        if c.kind == .added {
            _ = try? await ops.run(["rm", "-f", "-q", "--ignore-unmatch", "--", c.path])
            try? FileManager.default.removeItem(atPath: rec.worktreePath + "/" + c.path)
        } else {
            for p in [c.oldPath, c.path].compactMap({ $0 }) { _ = try? await ops.run(["checkout", base, "--", p]) }
            _ = try? await ops.run(["reset", "-q", "--", c.path])
        }
        await manager.refreshDiffStat(sessionID)
        reload()
    }

}
