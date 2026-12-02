import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI

/// Changed files of a session against its base. Double-click opens the diff; opening every file marks the session reviewed.
@MainActor
public final class ReviewChangesView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    public let sessionID: UUID
    private let manager: SessionManager
    private let settings: AppSettings
    public private(set) var files: [SessionChange] = []
    public private(set) var viewed: Set<String> = []

    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let feedback = NSTextField()
    private let revertButton: FlatButton
    private let sendButton: FlatButton

    public init(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        self.manager = manager; self.sessionID = sessionID; self.settings = settings
        revertButton = FlatButton(title: "Revert File", style: .secondary, target: nil, action: nil)
        sendButton = FlatButton(title: "Send Feedback", style: .primary, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 720, height: 480))
        build()
        Task { await reload() }
    }
    public required init?(coder: NSCoder) { fatalError() }

    private var record: AgentSessionRecord? { manager.sessions.first { $0.id == sessionID } }

    public override var isOpaque: Bool { true }
    public override func draw(_ dirtyRect: NSRect) {
        ChromeTheme.current(for: self).panel.setFill(); bounds.fill()
    }

    private func build() {
        for (id, title, w) in [("viewed", "Viewed", 60.0), ("kind", "Status", 80.0), ("path", "File", 520.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); c.title = title; c.width = w
            if id == "path" { c.resizingMask = .autoresizingMask }
            table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        table.doubleAction = #selector(openSelected)
        table.target = self
        table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        summary.font = .systemFont(ofSize: 12, weight: .medium); summary.textColor = .labelColor
        summary.translatesAutoresizingMaskIntoConstraints = false
        revertButton.target = self; revertButton.action = #selector(revertSelected)
        sendButton.target = self; sendButton.action = #selector(sendFeedback)
        feedback.placeholderString = "Feedback for the agent (e.g. src/app.php:12 should validate input)"
        feedback.target = self; feedback.action = #selector(sendFeedback)
        feedback.translatesAutoresizingMaskIntoConstraints = false
        let bar = NSStackView(views: [feedback, sendButton, revertButton])
        bar.orientation = .horizontal; bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(summary); addSubview(scroll); addSubview(bar)
        NSLayoutConstraint.activate([
            summary.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            summary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            summary.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            feedback.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    // MARK: Data

    public func reload() async {
        guard let rec = record else { return }
        files = await SessionChanges.files(for: rec)
        viewed = viewed.intersection(files.map(\.path))
        table.reloadData()
        updateSummary()
    }

    private func updateSummary() {
        let stat = record?.diffStat
        let counts = stat.map { "  (+\($0.added) \u{2212}\($0.removed))" } ?? ""
        summary.stringValue = files.isEmpty ? "No changes in this session" :
            "\(files.count) changed file\(files.count == 1 ? "" : "s")\(counts) \u{00B7} \(viewed.count) of \(files.count) viewed"
    }

    /// Marks a file as viewed; once every file has been opened the session counts as reviewed.
    public func markViewed(_ path: String) {
        viewed.insert(path)
        table.reloadData()
        updateSummary()
        if !files.isEmpty, viewed.count == files.count { manager.markReviewed(sessionID) }
    }

    // MARK: Actions

    /// Opens the diff of a file (base on the left, worktree on the right) and marks it viewed.
    public func open(_ change: SessionChange) async {
        guard let rec = record else { return }
        let ops = GitOperations(root: rec.worktreePath)
        let base = (try? await ops.run(["merge-base", rec.baseBranch, "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rec.baseBranch
        let left = change.kind == .added ? "" : (await ops.fileAt(ref: base, path: change.oldPath ?? change.path) ?? "")
        let right = change.kind == .deleted ? "" : ((try? String(contentsOfFile: rec.worktreePath + "/" + change.path, encoding: .utf8)) ?? "")
        DiffWindow.show(title: change.path, leftTitle: "\(rec.baseBranch)", left: left, rightTitle: "\(rec.title)", right: right,
                        language: Language.detect(path: change.path), settings: settings)
        markViewed(change.path)
    }

    @objc private func openSelected() {
        guard table.clickedRow >= 0, files.indices.contains(table.clickedRow) else { return }
        let c = files[table.clickedRow]
        Task { await open(c) }
    }

    @objc private func revertSelected() {
        guard table.selectedRow >= 0, files.indices.contains(table.selectedRow), let rec = record, let window else { return }
        let c = files[table.selectedRow]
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
        await reload()
    }

    @objc private func sendFeedback() {
        var text = feedback.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if table.selectedRow >= 0, files.indices.contains(table.selectedRow), !text.contains(files[table.selectedRow].path) {
            text = "\(files[table.selectedRow].path): \(text)"
        }
        feedback.stringValue = ""
        let id = sessionID
        Task { await manager.send(id, prompt: text, attachments: []) }
    }

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    public func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        let f = files[row]
        switch tableColumn?.identifier.rawValue {
        case "viewed": return viewed.contains(f.path) ? "\u{2713}" : ""
        case "kind": return f.kind.rawValue.capitalized
        default: return f.oldPath.map { "\($0) \u{2192} \(f.path)" } ?? f.path
        }
    }

    public func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool { false }
}

/// Hosts a `ReviewChangesView` in a window, retained while shown.
@MainActor
public final class ReviewChangesWindow: NSObject, NSWindowDelegate {
    private static var open: [ReviewChangesWindow] = []
    public let view: ReviewChangesView
    private let window: NSWindow

    public static func show(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        if let w = open.first(where: { $0.view.sessionID == sessionID }) { w.window.makeKeyAndOrderFront(nil); return }
        let w = ReviewChangesWindow(manager: manager, sessionID: sessionID, settings: settings)
        open.append(w)
        w.window.center(); w.window.makeKeyAndOrderFront(nil)
    }

    /// PNG of the topmost review window's contents (automation harness).
    public static func snapshotPNG() -> Data? {
        guard let v = open.last?.view, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    init(manager: SessionManager, sessionID: UUID, settings: AppSettings) {
        view = ReviewChangesView(manager: manager, sessionID: sessionID, settings: settings)
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Review Changes \u{2013} " + (manager.sessions.first { $0.id == sessionID }?.title ?? "Session")
        window.contentView = view
        window.delegate = self
    }

    public func windowWillClose(_ notification: Notification) { Self.open.removeAll { $0 === self } }
}
