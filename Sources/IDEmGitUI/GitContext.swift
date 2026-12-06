import AppKit
import IDEmCore
import IDEmGit

/// Shared state for the three tabs: repository root, callbacks, busy status and alert helpers.
@MainActor final class GitContext {
    var root: String
    var settings: AppSettings
    var onOpenFile: ((String, Int) -> Void)?
    var onRepositoryChanged: (() -> Void)?
    /// Called when an operation changed the repository; panels reload themselves.
    var onChanged: (() -> Void)?
    var onBusy: ((Bool, String) -> Void)?
    private var busyCount = 0

    init(root: String, settings: AppSettings) { self.root = root; self.settings = settings }

    var ops: GitOperations { GitOperations(root: root) }

    /// Runs `work` with a spinner + status text; shows git's stderr in an alert on failure.
    @discardableResult
    func run(_ status: String, notify: Bool = true, _ work: @escaping () async throws -> Void) async -> Bool {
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
            showError(error, title: status)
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
        a.runModal()
    }

    /// Full error text (git's stderr) in a scrollable alert.
    func showDetails(title: String, text: String) {
        let a = NSAlert()
        a.messageText = "\(title) failed"
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        tv.isEditable = false
        tv.string = text
        tv.font = .monospacedSystemFont(ofSize: UI.Font.caption, weight: .regular) // font-sweep: allow git output body
        tv.autoresizingMask = [.width]
        let sc = GitKit.scroll(tv)
        sc.frame = NSRect(x: 0, y: 0, width: 520, height: 220)
        sc.hasVerticalScroller = true
        a.accessoryView = sc
        a.runModal()
    }

    func confirm(_ message: String, info: String = "", ok: String, destructive: Bool = true) -> Bool {
        let a = NSAlert()
        a.messageText = message
        a.informativeText = info
        a.alertStyle = destructive ? .warning : .informational
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    func prompt(_ title: String, message: String = "", value: String = "", ok: String = "OK", allowEmpty: Bool = false) -> String? {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "Cancel")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        f.stringValue = value
        a.accessoryView = f
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let s = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.isEmpty && !allowEmpty) ? nil : s
    }

    func showDiff(path: String, leftTitle: String, left: String, rightTitle: String, right: String) {
        let name = (path as NSString).lastPathComponent
        DiffWindow.show(title: name, leftTitle: leftTitle, left: left, rightTitle: rightTitle, right: right,
                        language: Language.detect(path: path), settings: settings)
    }

    static func readFile(_ path: String) -> String {
        guard let d = FileManager.default.contents(atPath: path) else { return "" }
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
