import AppKit
import MokaCore
import MokaGit

/// Shared state for the three tabs: repository root, callbacks, busy status and alert helpers.
@MainActor final class GitContext {
    var root: String
    var settings: AppSettings
    var onOpenFile: ((String, Int) -> Void)?
    var onRepositoryChanged: (() -> Void)?
    /// Called when an operation changed the repository; panels reload themselves.
    var onChanged: (() -> Void)?
    var onBusy: ((Bool, String) -> Void)?
    /// Set when the host shows diffs in place (the project window's editor area). Without it a diff opens a window.
    var onShowDiff: ((GitDiffRequest) -> Void)?
    /// Opens a file with conflict marks where they can be resolved (absolute path).
    var onResolveConflicts: ((String) -> Void)?
    /// Shows the commits that changed a file (absolute path).
    var onShowHistory: ((String) -> Void)?
    /// An operation stopped because that many files have conflicts: its name, and what Git said.
    var onConflicts: ((String, Int, String) -> Void)?
    private var busyCount = 0

    init(root: String, settings: AppSettings) { self.root = root; self.settings = settings }

    var ops: GitOperations { GitOperations(root: root) }

    /// Runs `work` with a spinner + status text; shows git's stderr in an alert on failure. `mayConflict`: it brings in
    /// changes of others, and stopping at conflicts is no failure.
    @discardableResult
    func run(_ status: String, notify: Bool = true, mayConflict: Bool = false, _ work: @escaping () async throws -> Void) async -> Bool {
        busyCount += 1
        onBusy?(true, status)
        defer {
            busyCount -= 1
            if busyCount == 0 { onBusy?(false, "") }
        }
        do {
            try await work()
            if notify { onChanged?(); onRepositoryChanged?() }
            return true
        } catch {
            let conflicts = mayConflict ? ((try? await ops.status()) ?? []).filter(\.isConflicted).count : 0
            if conflicts > 0, let onConflicts {
                onConflicts(status, conflicts, error.localizedDescription)
                onRepositoryChanged?()
            } else { showError(error, title: status) }
            onChanged?()
            return false
        }
    }

    /// Set by the tool window to show errors in its status row; falls back to an alert.
    var onError: ((String, String) -> Void)?

    func showError(_ error: Error, title: String) {
        if let onError { onError(title, error.localizedDescription); return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "\(title) failed"
        a.informativeText = error.localizedDescription
        a.runInStyle()
    }

    /// Full error text (git's stderr) in a scrollable alert.
    func showDetails(title: String, text: String) {
        _ = FormPanel(title: "\(title) failed", fields: [.longText(initial: text, editable: false, mono: true, height: 240)],
                      confirm: "OK", cancel: nil, width: 600).runModal()
    }

    func confirm(_ message: String, info: String = "", ok: String, destructive: Bool = true) -> Bool {
        let a = NSAlert()
        a.messageText = message
        a.informativeText = info
        a.alertStyle = destructive ? .warning : .informational
        a.addButton(withTitle: ok).hasDestructiveAction = destructive
        a.addButton(withTitle: "Cancel")
        return a.runInStyle() == .alertFirstButtonReturn
    }

    func prompt(_ title: String, message: String = "", value: String = "", ok: String = "OK", allowEmpty: Bool = false) -> String? {
        guard let r = FormPanel(title: title, message: message, fields: [.text(initial: value)], confirm: ok).runModal() else { return nil }
        let s = r.trimmed(0)
        return (s.isEmpty && !allowEmpty) ? nil : s
    }

    func showDiff(path: String, leftTitle: String, left: String?, rightTitle: String, right: String?, reload: GitDiffRequest.Reload? = nil,
                  atLastChange: Bool = false, partial: GitDiffRequest.Partial? = nil, staged: String? = nil,
                  step: (@MainActor @Sendable (Bool) -> Bool)? = nil) {
        if let onShowDiff {
            let title = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
            var request = GitDiffRequest(path: path, title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle, right: right,
                                         reload: reload)
            request.atLastChange = atLastChange
            request.step = step
            request.partial = partial; request.staged = staged
            onShowDiff(request)
            return
        }
        let name = (path as NSString).lastPathComponent
        DiffWindow.show(title: name, leftTitle: leftTitle, left: left ?? "", rightTitle: rightTitle, right: right ?? "",
                        language: Language.detect(path: path), settings: settings)
    }

    /// The file as Git sees it: empty when it is gone, the target of a link, and nil when it cannot be read.
    nonisolated static func readFile(_ path: String) -> String? {
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) { return target }
        guard let d = FileManager.default.contents(atPath: path) else { return FileManager.default.fileExists(atPath: path) ? nil : "" }
        return String(decoding: d, as: UTF8.self)
    }
}

// MARK: - small AppKit helpers

@MainActor enum GitKit {
    static func scroll(_ v: NSView) -> NSScrollView {
        let s = NSScrollView()
        s.documentView = v
        s.hasVerticalScroller = true
        s.autohidesScrollers = true
        s.drawsBackground = false
        s.borderType = .noBorder
        return s
    }

    static func fill(_ child: NSView, in parent: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
        ])
    }

    /// Reusable flat row view for outline/table delegates.
    static func rowView(_ tv: NSTableView) -> NSTableRowView {
        let id = NSUserInterfaceItemIdentifier("flatRow")
        if let r = tv.makeView(withIdentifier: id, owner: nil) as? FlatRowView { return r }
        let r = FlatRowView(); r.identifier = id; return r
    }

    static func themeTable(_ t: NSTableView) {
        UIStyle.styleTable(t)
        t.selectionHighlightStyle = .regular
        t.backgroundColor = .clear
    }
}
