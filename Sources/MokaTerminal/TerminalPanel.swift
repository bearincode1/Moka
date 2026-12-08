import AppKit
import MokaCore
import SwiftTerm

/// One shell process rendered by SwiftTerm.
public final class TerminalSession: NSObject, LocalProcessTerminalViewDelegate {
    public let view: LocalProcessTerminalView
    public let cwd: String
    public private(set) var title: String
    public private(set) var isRunning = false
    /// When set, the tab title stays fixed (e.g. "Run", "claude").
    public var fixedTitle: String? { didSet { if let fixedTitle { title = fixedTitle } } }
    /// A shell in a production pod: the tab's title starts with "PROD ·" and is drawn in the danger colour.
    public var isProduction = false
    public var onChange: (() -> Void)?

    private let shell: String

    public init(cwd: String, shell: String, font: NSFont, index: Int) {
        self.cwd = cwd
        self.shell = shell
        self.title = "Local \(index)"
        self.view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        super.init()
        view.font = font
        view.processDelegate = self
        view.translatesAutoresizingMaskIntoConstraints = false
        applyColors()
    }

    public func start() {
        guard !isRunning else { return }
        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        let inherited = ProcessInfo.processInfo.environment
        for key in ["HOME", "USER", "LOGNAME", "SSH_AUTH_SOCK", "LANG", "TMPDIR"] {
            if let v = inherited[key] { env.append("\(key)=\(v)") }
        }
        env.append("PATH=\(inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")")
        env.append("TERM_PROGRAM=Moka")
        let execName = "-" + (shell as NSString).lastPathComponent   // login shell
        view.startProcess(executable: shell, args: [], environment: env, execName: execName, currentDirectory: cwd)
        isRunning = true
    }

    public func terminate() {
        if isRunning { view.terminate() }
        isRunning = false
    }

    public func applyColors() {
        // Same background as the editor, text from the theme (follows theme + appearance).
        let t = ChromeTheme.current()
        view.nativeBackgroundColor = t.editor
        view.nativeForegroundColor = t.text
        view.needsDisplay = true
    }

    // MARK: LocalProcessTerminalViewDelegate
    public func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    public func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async {
            if !title.isEmpty, self.fixedTitle == nil { self.title = String(title.prefix(30)) }
            self.onChange?()
        }
    }
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        NSLog("Moka terminal failed to start: \(error)")
    }
    public func processTerminated(source: TerminalView, exitCode: Int32?) {
        NSLog("Moka terminal exited: code=\(String(describing: exitCode)) shell=\(shell) cwd=\(cwd)")
        DispatchQueue.main.async {
            self.isRunning = false
            self.onChange?()
        }
    }
}

/// Bottom panel with terminal tabs. Sessions are grouped per worktree path; switching worktrees
/// swaps the visible group while the other groups keep running in the background.
public final class TerminalPanel: NSView {
    public var shell: String
    public var font: NSFont
    /// Called when the panel wants to be hidden (e.g. last tab closed).
    public var onRequestHide: (() -> Void)?

    private var groups: [String: [TerminalSession]] = [:]
    private var activeIndex: [String: Int] = [:]
    private var currentPath: String?
    private var sessionCounter = 0

    private let tabBar = NSStackView()
    private let container = NSView()
    private let header = NSView()
    private let addButton = NSButton()
    private let roastAddButton = RoastButton(kind: .icon(.terminal, fallbackSymbol: "plus"), title: "", target: nil, action: nil)
    private var headerHeight: NSLayoutConstraint!
    private var roastObserver: RoastAppearanceObserver?

    public init(shell: String, font: NSFont) {
        self.shell = shell
        self.font = font
        super.init(frame: .zero)
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        header.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        tabBar.orientation = .horizontal
        tabBar.spacing = 14
        addSubview(header)
        addSubview(container)
        header.addSubview(tabBar)

        let title = NSTextField(labelWithString: "Terminal")
        title.font = UI.Font.ui(11, .semibold)
        title.textColor = .secondaryLabelColor
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        let add = addButton
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New terminal")!
        add.target = self; add.action = #selector(addTapped)
        add.isBordered = false
        add.toolTip = "New terminal tab"
        add.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(add)
        roastAddButton.target = self; roastAddButton.action = #selector(addTapped)
        roastAddButton.toolTip = "New terminal tab"
        roastAddButton.translatesAutoresizingMaskIntoConstraints = false
        roastAddButton.isHidden = true
        header.addSubview(roastAddButton)
        let hide = NSButton(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Hide")!, target: self, action: #selector(hideTapped))
        hide.isBordered = false
        hide.toolTip = "Hide terminal (⌥F12)"
        hide.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(hide)

        // The IDE's tool window header shows the title and the hide button.
        title.isHidden = true
        hide.isHidden = true
        let sep = NSBox(); sep.boxType = .separator; sep.translatesAutoresizingMaskIntoConstraints = false
        sep.isHidden = true
        addSubview(sep)

        headerHeight = header.heightAnchor.constraint(equalToConstant: 26)
        NSLayoutConstraint.activate([
            headerHeight,
            roastAddButton.leadingAnchor.constraint(equalTo: tabBar.trailingAnchor, constant: 6),
            roastAddButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: sep.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tabBar.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            tabBar.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            add.leadingAnchor.constraint(equalTo: tabBar.trailingAnchor, constant: 6),
            add.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            hide.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            hide.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            container.topAnchor.constraint(equalTo: header.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        roastObserver = RoastAppearanceObserver { [weak self] in self?.applyRoastHeader() }
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); roastObserver?.appearanceChanged() }

    /// Swaps the header between today's flat text tabs and the Roast look (quiet / plain RoastButtons, enamel add button,
    /// a taller header). Only the header is rebuilt: the terminal grid keeps its view and focus.
    func applyRoastHeader() {
        let isRoast = IconCatalog.isRoast(for: self)
        addButton.isHidden = isRoast
        roastAddButton.isHidden = !isRoast
        headerHeight.constant = isRoast ? 40 : 26
        tabBar.spacing = isRoast ? 4 : 14
        rebuildTabs()
    }

    var tabButtonsForTesting: [NSButton] { tabBar.arrangedSubviews.compactMap { $0 as? NSButton } }
    var visibleAddButtonForTesting: NSButton { roastAddButton.isHidden ? addButton : roastAddButton }
    var headerHeightForTesting: CGFloat { headerHeight.constant }

    @objc private func addTapped() { newSession() }
    @objc private func hideTapped() { onRequestHide?() }

    /// Shows the terminals of the given worktree, creating the first one lazily.
    public func show(worktreePath path: String, createIfEmpty: Bool = true) {
        currentPath = path
        if (groups[path] ?? []).isEmpty && createIfEmpty { newSession() } else { refresh() }
    }

    public func newSession() {
        guard let path = currentPath else { return }
        sessionCounter += 1
        let s = TerminalSession(cwd: path, shell: shell, font: font, index: (groups[path]?.count ?? 0) + 1)
        s.onChange = { [weak self] in self?.refreshTabLabels() }
        groups[path, default: []].append(s)
        activeIndex[path] = groups[path]!.count - 1
        s.start()
        refresh()
        focusActive()
    }

    public func closeActiveSession() {
        guard let path = currentPath, var list = groups[path], !list.isEmpty else { return }
        let i = min(activeIndex[path] ?? 0, list.count - 1)
        list[i].terminate()
        list[i].view.removeFromSuperview()
        list.remove(at: i)
        groups[path] = list
        activeIndex[path] = max(0, i - 1)
        refresh()
        if list.isEmpty { onRequestHide?() }
    }

    public func focusActive() {
        guard let s = activeSession else { return }
        window?.makeFirstResponder(s.view)
    }

    public var activeSession: TerminalSession? {
        guard let path = currentPath, let list = groups[path], !list.isEmpty else { return nil }
        return list[min(activeIndex[path] ?? 0, list.count - 1)]
    }

    /// Number of terminals still running for a worktree (shown in the worktree switcher).
    public func runningCount(for path: String) -> Int {
        groups[path]?.filter(\.isRunning).count ?? 0
    }

    public func sessionCount(for path: String) -> Int { groups[path]?.count ?? 0 }

    /// Sends text to the active terminal (e.g. "Run in terminal").
    public func send(_ text: String) {
        activeSession?.view.send(txt: text)
    }

    /// Runs a command in a named tab (created if needed). With `reuse`, an existing tab of that name
    /// receives the command (Ctrl-C first, so a previous run is interrupted). A `production` tab is marked
    /// (see `TerminalSession.isProduction`); a reused tab keeps its mark.
    public func runInDedicatedTab(named name: String, command: String, reuse: Bool = true, production: Bool = false) {
        guard let path = currentPath else { return }
        if reuse, let list = groups[path], let i = list.firstIndex(where: { $0.fixedTitle == name && $0.isRunning }) {
            activeIndex[path] = i
            refresh()
            list[i].view.send(txt: "\u{3}")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { list[i].view.send(txt: "clear; " + command + "\n") }
            focusActive()
            return
        }
        newSession()
        guard let s = activeSession else { return }
        s.isProduction = production
        s.fixedTitle = production ? "PROD · \(name)" : name
        s.onChange?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { s.view.send(txt: command + "\n") }
    }

    /// Visible text of the active terminal (for tests/automation).
    public func activeBufferText() -> String {
        guard let v = activeSession?.view else { return "" }
        v.selectAll(nil)
        let text = v.getSelection() ?? ""
        v.selectNone()
        return text
    }

    public func terminateAll() {
        for list in groups.values { list.forEach { $0.terminate() } }
        groups.removeAll()
    }

    public func terminateSessions(for path: String) {
        groups[path]?.forEach { $0.terminate(); $0.view.removeFromSuperview() }
        groups[path] = nil
    }

    public func applyAppearance() {
        groups.values.flatMap { $0 }.forEach { $0.applyColors() }
    }

    public func update(font: NSFont, shell: String) {
        self.font = font
        self.shell = shell
        groups.values.flatMap { $0 }.forEach { $0.view.font = font }
    }

    private func refresh() {
        container.subviews.forEach { $0.removeFromSuperview() }
        rebuildTabs()
        guard let path = currentPath, let list = groups[path] else { return }
        let active = min(activeIndex[path] ?? 0, max(0, list.count - 1))
        if !list.isEmpty {
            let v = list[active].view
            container.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: container.topAnchor),
                v.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
    }

    /// Rebuilds only the tab buttons (the terminal grid is left alone).
    private func rebuildTabs() {
        tabBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let path = currentPath, let list = groups[path] else { return }
        let active = min(activeIndex[path] ?? 0, max(0, list.count - 1))
        let isRoast = IconCatalog.isRoast(for: self)
        for (i, s) in list.enumerated() {
            let label = s.title + (s.isRunning ? "" : " (exited)")
            if isRoast {
                let rb = RoastButton(kind: .text(quiet: i == active), title: label, target: self, action: #selector(tabTapped(_:)))
                rb.tag = i
                rb.titleColorOverride = s.isProduction ? UI.Status.danger : nil
                rb.translatesAutoresizingMaskIntoConstraints = false
                rb.heightAnchor.constraint(equalToConstant: 30).isActive = true
                rb.menu = tabMenu(i)
                tabBar.addArrangedSubview(rb)
                continue
            }
            let b = NSButton(title: label, target: self, action: #selector(tabTapped(_:)))
            b.tag = i
            // New UI flat tabs: text only, active one bold with an accent underline.
            b.isBordered = false
            let theme = ChromeTheme.current(for: self)
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .font: UI.Font.ui(12, i == active ? .semibold : .regular),
                .foregroundColor: s.isProduction ? UI.Status.danger : (i == active ? theme.text : theme.secondaryText)])
            if i == active {
                let line = NSView()
                line.wantsLayer = true
                line.layer?.backgroundColor = theme.accent.cgColor
                line.translatesAutoresizingMaskIntoConstraints = false
                b.addSubview(line)
                NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo: b.leadingAnchor), line.trailingAnchor.constraint(equalTo: b.trailingAnchor),
                                             line.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: 5), line.heightAnchor.constraint(equalToConstant: 2)])
            }
            b.menu = tabMenu(i)
            tabBar.addArrangedSubview(b)
        }
    }

    private func tabMenu(_ i: Int) -> NSMenu {
        let menu = NSMenu()
        let close = NSMenuItem(title: "Close Tab", action: #selector(closeTab(_:)), keyEquivalent: "")
        close.tag = i; close.target = self
        menu.addItem(close)
        return menu
    }

    /// A shell can change its OSC title while the user is typing. Update the tab button in place so
    /// those notifications don't detach and reattach the terminal view (which drops keyboard focus).
    private func refreshTabLabels() {
        guard let path = currentPath, let list = groups[path], !list.isEmpty else { return }
        let active = min(activeIndex[path] ?? 0, list.count - 1)
        let theme = ChromeTheme.current(for: self)
        for case let button as NSButton in tabBar.arrangedSubviews {
            let i = button.tag
            guard list.indices.contains(i) else { continue }
            let session = list[i]
            let title = session.title + (session.isRunning ? "" : " (exited)")
            button.title = title
            if let rb = button as? RoastButton {   // a RoastButton draws its own title
                rb.titleColorOverride = session.isProduction ? UI.Status.danger : nil
                continue
            }
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: UI.Font.ui(12, i == active ? .semibold : .regular),
                .foregroundColor: session.isProduction ? UI.Status.danger : (i == active ? theme.text : theme.secondaryText),
            ])
        }
    }

    @objc private func tabTapped(_ sender: NSButton) {
        guard let path = currentPath else { return }
        activeIndex[path] = sender.tag
        refresh()
        focusActive()
    }

    @objc private func closeTab(_ sender: NSMenuItem) {
        guard let path = currentPath else { return }
        activeIndex[path] = sender.tag
        closeActiveSession()
    }
}
