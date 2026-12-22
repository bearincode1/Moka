import AppKit

/// Shows an `NSAlert` as one of Moka's dialogs: the theme's panel, heading and buttons instead of the system's box.
/// The alert stays the description of what is asked (title, text, buttons, accessory), and the answer its usual
/// response, so callers and tests keep talking about an `NSAlert`.
///
/// One rule for every question: the action is on the right with the way out beside it, and Return never does something
/// that `hasDestructiveAction` says cannot be undone: it takes the way out, as Escape does.
@MainActor final class AlertPanel: NSObject {
    private final class Panel: NSPanel {
        var onReturn: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if super.performKeyEquivalent(with: event) { return true }
            guard event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76, !(firstResponder is NSTextView), let onReturn else { return false }
            onReturn()
            return true
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76, let onReturn { onReturn() } else { super.keyDown(with: event) }
        }
    }

    /// What each button of the alert is for, in the alert's order.
    struct Roles: Equatable {
        /// The way out: Escape, and Return when the action destroys something.
        var safe: Int?
        /// The answer the question is about; on the right.
        var action: Int
        var destructive: Bool

        init(titles: [String], destructive flags: [Bool]) {
            let anyDestructive = flags.contains(true)
            let out = titles.count > 1 ? titles.firstIndex { $0 == "Cancel" || $0 == "Close" } ?? (anyDestructive ? flags.firstIndex(of: false) : nil) : nil
            let answer = titles.indices.first { $0 != out } ?? 0
            safe = out
            action = answer
            destructive = titles.count > 1 && flags[answer]
        }
    }

    private static var shown: [AlertPanel] = []

    private let alert: NSAlert
    /// Internal for tests.
    let panel: NSPanel
    private let root = RoastSheetRoot()
    let roles: Roles
    /// In the alert's order.
    private(set) var buttons: [RoastButton] = []
    private var host: NSWindow?
    private var completion: ((NSApplication.ModalResponse) -> Void)?
    private var isModal = false

    init(_ alert: NSAlert) {
        self.alert = alert
        let titles = alert.buttons.isEmpty ? ["OK"] : alert.buttons.map(\.title)
        let flags = alert.buttons.isEmpty ? [false] : alert.buttons.map(\.hasDestructiveAction)
        roles = Roles(titles: titles, destructive: flags)
        let window = Panel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        panel = window
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = alert.messageText
        for (i, title) in titles.enumerated() { buttons.append(button(title, index: i, destructive: flags[i])) }
        build()
        if let safe = roles.safe, roles.destructive { window.onReturn = { [weak self] in self?.finish(safe) } }
    }

    private func button(_ title: String, index: Int, destructive: Bool) -> RoastButton {
        let isAction = index == roles.action
        let kind: ButtonKind = isAction && !roles.destructive ? .primary(shortcut: nil) : .text(quiet: index != roles.safe)
        let b = RoastButton(kind: kind, title: title, target: self, action: #selector(tapped(_:)))
        b.tag = index
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if destructive { b.titleColorOverride = UI.Status.danger }
        if index == roles.safe { b.keyEquivalent = "\u{1b}" } else if isAction, !roles.destructive { b.keyEquivalent = "\r" }
        return b
    }

    private func build() {
        let width: CGFloat = max(440, (alert.accessoryView?.frame.width ?? 0) + 48)
        root.fill = { $0.panel }
        panel.contentView = root
        let heading = NSTextField(wrappingLabelWithString: alert.messageText)
        heading.font = UI.Font.heading(20)
        heading.textColor = UI.dynamic { $0.text }
        heading.isSelectable = false
        var rows: [NSView] = [heading]
        let text = alert.informativeText
        if text.count > 700 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 12 {
            // The output of a tool: as long as it is, the buttons stay on screen.
            let area = FieldTextArea(editable: false, mono: true, height: 200)
            area.textView.string = text
            rows.append(area)
        } else if !text.isEmpty {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = UI.Font.ui(13)
            label.textColor = UI.dynamic { $0.secondaryText }
            label.isSelectable = true
            rows.append(label)
        }
        if let view = alert.accessoryView {
            let size = view.frame.size
            view.translatesAutoresizingMaskIntoConstraints = false
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: size.height).isActive = true
            rows.append(view)
        }
        rows.append(buttonRow(width: width - 48))

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(8, after: heading)
        stack.setCustomSpacing(22, after: rows[rows.count - 2])
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: width),
        ])
        for v in rows { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        for _ in 0..<2 {
            root.layoutSubtreeIfNeeded()
            panel.setContentSize(root.fittingSize)
        }
    }

    /// Action on the right, the way out beside it, the rest before them; one under another when they do not fit.
    private func buttonRow(width: CGFloat) -> NSView {
        let rest = buttons.indices.filter { $0 != roles.safe && $0 != roles.action }.reversed().map { buttons[$0] }
        let row = rest + [roles.safe.map { buttons[$0] }].compactMap { $0 } + [buttons[roles.action]]
        let fits = row.reduce(-8) { $0 + $1.intrinsicContentSize.width + 8 } <= width
        let stack: NSStackView
        if fits {
            stack = NSStackView(views: [NSView()] + row)
            stack.spacing = 8
        } else {
            let inOrder = buttons.indices.filter { $0 != roles.safe }.map { buttons[$0] }
            stack = NSStackView(views: inOrder + [roles.safe.map { buttons[$0] }].compactMap { $0 })
            stack.orientation = .vertical
            stack.spacing = 8
            for b in buttons { b.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        return stack
    }

    // MARK: Showing

    func begin(for window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        self.completion = completion
        present(on: window)
    }

    func runModal() -> NSApplication.ModalResponse {
        var out = NSApplication.ModalResponse.cancel
        completion = { out = $0 }
        isModal = true
        // A window that already shows a sheet would keep this one waiting behind it.
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        present(on: window?.attachedSheet == nil ? window : nil)
        NSApp.runModal(for: panel)
        return out
    }

    private func present(on window: NSWindow?) {
        Self.shown.append(self)
        host = window
        if let window { window.beginSheet(panel) } else { panel.center(); panel.makeKeyAndOrderFront(nil) }
        panel.makeFirstResponder(alert.accessoryView?.firstTextInput)
    }

    @objc private func tapped(_ sender: NSButton) { finish(sender.tag) }

    func finish(_ index: Int) {
        guard let done = completion else { return }
        completion = nil
        if isModal { NSApp.stopModal() }
        if let host { host.endSheet(panel) } else { panel.orderOut(nil) }
        Self.shown.removeAll { $0 === self }
        done(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    // MARK: Test hooks

    var snapshotView: NSView { root }
    var returnTakes: Int? {
        if let i = buttons.firstIndex(where: { $0.keyEquivalent == "\r" }) { return i }
        return roles.destructive ? roles.safe : nil
    }
}

private extension NSView {
    /// The field a form's caret starts in.
    var firstTextInput: NSView? {
        if let field = self as? NSTextField, field.isEditable { return field }
        if let text = self as? NSTextView, text.isEditable { return text }
        return subviews.lazy.compactMap(\.firstTextInput).first
    }
}

public extension NSAlert {
    /// Asks in Moka's own dialog and waits for the answer.
    @discardableResult func runInStyle() -> NSApplication.ModalResponse { AlertPanel(self).runModal() }

    /// Asks in Moka's own dialog, as a sheet on `window` (centred when nil).
    func beginInStyle(for window: NSWindow?, completion: ((NSApplication.ModalResponse) -> Void)? = nil) {
        AlertPanel(self).begin(for: window) { completion?($0) }
    }
}
