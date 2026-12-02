import AppKit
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

    func showError(_ error: Error, title: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "\(title) failed"
        a.informativeText = error.localizedDescription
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

enum UI {
    static func button(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        if let s = symbol, let img = NSImage(systemSymbolName: s, accessibilityDescription: title) {
            b.image = img
            b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        return b
    }

    static func scroll(_ v: NSView) -> NSScrollView {
        let s = NSScrollView()
        s.documentView = v
        s.hasVerticalScroller = true
        s.drawsBackground = false
        s.borderType = .noBorder
        return s
    }

    static func label(_ s: String = "", size: CGFloat = 11, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    static func statusColor(_ k: ChangedFile.Kind) -> NSColor {
        switch k {
        case .added, .copied: return .systemGreen
        case .deleted: return .systemRed
        case .modified, .renamed, .typeChanged: return .systemBlue
        case .other: return .labelColor
        }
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
}
