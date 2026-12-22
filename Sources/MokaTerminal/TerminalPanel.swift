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
        // Same background as the editor, text from the theme (follows theme + appearance), the caret in the accent
        // and the ANSI palette from the theme's roles, so a prompt's colours match the rest of the window.
        let t = ChromeTheme.current(for: view)
        view.nativeBackgroundColor = t.editor
        view.nativeForegroundColor = t.text
        view.caretColor = t.accent
        view.caretTextColor = t.editor
        view.progressBarColor = t.accent
        view.selectedTextBackgroundColor = t.accent.withAlphaComponent(t.isDark ? 0.30 : 0.22)
        view.installColors(Self.ansiPalette(t))
        view.needsDisplay = true
    }

    /// The 16 ANSI colours from the theme: red poppy, green meadow, yellow marigold, blue lagoon, magenta plum,
    /// cyan lagoon toward meadow; black and white are the ink and the quiet text so both stay legible on the paper.
    static func ansiPalette(_ t: ChromeTheme) -> [SwiftTerm.Color] {
        func c(_ color: NSColor) -> SwiftTerm.Color {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return SwiftTerm.Color(red: UInt16(rgb.redComponent * 65535), green: UInt16(rgb.greenComponent * 65535),
                                   blue: UInt16(rgb.blueComponent * 65535))
        }
        let cyan = t.lagoon.blended(withFraction: 0.35, of: t.meadow) ?? t.lagoon
        let black = t.isDark ? t.document : t.text, white = t.isDark ? t.text : t.mutedText
        let normal = [black, t.poppy, t.meadow, t.marigold, t.lagoon, t.plum, cyan, white]
        let bright = [t.mutedText, t.poppy, t.meadow, t.tangerine, t.accent, t.plum, cyan, t.text]
        return (normal + bright).map(c)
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
///
/// Folio II: a 37 pt header on the editor paper with the bottom tools as text tabs ("Terminal / Tests / Problems",
/// Terminal active), the terminal sessions as small mono tabs when there is more than one (or a named one), and
/// + (new terminal), × (close terminal) and − (hide the panel) on the right. The grid below uses the editor font and the theme's ANSI
/// colours, with the caret in the accent.
public final class TerminalPanel: ThemedView {
    public var shell: String
    public var font: NSFont
    /// Called when the panel wants to be hidden (e.g. last tab closed).
    public var onRequestHide: (() -> Void)?

    private var groups: [String: [TerminalSession]] = [:]
    private var activeIndex: [String: Int] = [:]
    private var currentPath: String?
    private var sessionCounter = 0

    /// The bottom tools reachable from the header. Terminal is this panel; the others are shown through the
    /// responder chain (the window controller's `showTestsTool:` / `showProblemsTool:`).
    static let toolTabs: [(title: String, action: String?)] = [("Terminal", nil), ("Tests", "showTestsTool:"), ("Problems", "showProblemsTool:")]

    private let header = ThemedView()
    private let toolStrip = FolioTabStrip(titles: TerminalPanel.toolTabs.map(\.title))
    private let tabBar = NSStackView()
    private let sessionDivider = FolioHairline(vertical: true)
    private let container = NSView()
    private let addButton = FolioIconButton(symbol: "plus", tip: "New terminal tab", target: nil, action: nil)
    private let closeButton = FolioIconButton(symbol: "xmark", tip: "Close terminal tab", target: nil, action: nil)
    private let hideButton = FolioIconButton(symbol: "minus", tip: "Hide (⇧⎋)", target: nil, action: nil)
    private var headerHeight: NSLayoutConstraint!
    private var themeObserver: RoastAppearanceObserver?

    public init(shell: String, font: NSFont) {
        self.shell = shell
        self.font = font
        super.init(frame: .zero)
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        fill = { $0.editor }
        header.fill = { $0.editor }
        for v in [header, container] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }

        toolStrip.translatesAutoresizingMaskIntoConstraints = false
        toolStrip.fill = { $0.editor }
        toolStrip.hairlineEdge = .top
        toolStrip.onSelect = { [weak self] i in self?.toolTabTapped(i) }
        header.addSubview(toolStrip)

        tabBar.orientation = .horizontal
        tabBar.spacing = 4
        tabBar.alignment = .centerY
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(tabBar)
        header.addSubview(sessionDivider)

        addButton.target = self; addButton.action = #selector(addTapped)
        closeButton.target = self; closeButton.action = #selector(closeTapped)
        hideButton.target = self; hideButton.action = #selector(hideTapped)
        toolStrip.setTrailing([addButton, closeButton, hideButton])

        headerHeight = header.heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeight,
            toolStrip.topAnchor.constraint(equalTo: header.topAnchor),
            toolStrip.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            toolStrip.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            toolStrip.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            sessionDivider.leadingAnchor.constraint(equalTo: toolStrip.buttons.last!.trailingAnchor, constant: 14),
            sessionDivider.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            sessionDivider.heightAnchor.constraint(equalToConstant: 16),
            tabBar.leadingAnchor.constraint(equalTo: sessionDivider.trailingAnchor, constant: 10),
            tabBar.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tabBar.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -116),
            container.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        themeObserver = RoastAppearanceObserver { [weak self] in self?.applyRoastHeader() }
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); themeObserver?.appearanceChanged() }

    /// Re-applies the header's colours and the terminals' palette after a theme or appearance change. Only the header
    /// is rebuilt: the terminal grid keeps its view and focus.
    func applyRoastHeader() {
        toolStrip.select(0, notify: false)
        rebuildTabs()
        applyAppearance()
    }

    var tabButtonsForTesting: [NSButton] { tabBar.arrangedSubviews.compactMap { $0 as? NSButton } }
    var toolTabsForTesting: [NSButton] { toolStrip.buttons }
    var visibleAddButtonForTesting: NSButton { addButton }
    var closeButtonForTesting: NSButton { closeButton }
    var headerHeightForTesting: CGFloat { headerHeight.constant }

    private func toolTabTapped(_ i: Int) {
        toolStrip.select(0, notify: false)   // this panel is the terminal: the others open their own tool
        guard let name = Self.toolTabs[i].action else { focusActive(); return }
        NSApp.sendAction(NSSelectorFromString(name), to: nil, from: self)
    }

    @objc private func closeTapped() { closeActiveSession() }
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

    /// Rebuilds only the session tabs (the terminal grid is left alone). One unnamed shell needs no tab of its own:
    /// the header's "Terminal" already names it.
    private func rebuildTabs() {
        tabBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let path = currentPath, let list = groups[path] else { sessionDivider.isHidden = true; return }
        let active = min(activeIndex[path] ?? 0, max(0, list.count - 1))
        let showsTabs = list.count > 1 || list.contains { $0.fixedTitle != nil }
        sessionDivider.isHidden = !showsTabs
        guard showsTabs else { return }
        for (i, s) in list.enumerated() {
            let b = SessionTabButton(title: Self.label(s), target: self, action: #selector(tabTapped(_:)))
            b.tag = i
            b.isActive = i == active
            b.isProduction = s.isProduction
            b.menu = tabMenu(i)
            b.onClose = { [weak self, weak b] in b.map { self?.closeTab(at: $0.tag) } }
            tabBar.addArrangedSubview(b)
        }
    }

    static func label(_ s: TerminalSession) -> String { s.title + (s.isRunning ? "" : " (exited)") }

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
        let buttons = tabButtonsForTesting.compactMap { $0 as? SessionTabButton }
        let wantsTabs = list.count > 1 || list.contains { $0.fixedTitle != nil }
        guard buttons.count == list.count, wantsTabs else { rebuildTabs(); return }
        for button in buttons where list.indices.contains(button.tag) {
            button.title = Self.label(list[button.tag])
            button.isProduction = list[button.tag].isProduction
        }
    }

    @objc private func tabTapped(_ sender: NSButton) {
        guard let path = currentPath else { return }
        activeIndex[path] = sender.tag
        refresh()
        focusActive()
    }

    @objc private func closeTab(_ sender: NSMenuItem) { closeTab(at: sender.tag) }

    /// Closes one tab; the one in front stays in front when another is closed.
    func closeTab(at i: Int) {
        guard let path = currentPath, let list = groups[path], list.indices.contains(i) else { return }
        let active = min(activeIndex[path] ?? 0, list.count - 1)
        guard i != active else { closeActiveSession(); return }
        activeIndex[path] = i
        closeActiveSession()
        activeIndex[path] = active > i ? active - 1 : active
        refresh()
    }
}

/// A terminal session's tab in the header: JetBrains Mono 12, quiet; the active one in ink on the selection wash. A
/// production shell's title is drawn in poppy. The pointer lights the tab and shows its close cross; a middle click
/// closes it, as in the editor's tabs.
final class SessionTabButton: NSButton {
    var isActive = false { didSet { needsDisplay = true; setAccessibilityValue(isActive) } }
    var isProduction = false { didSet { needsDisplay = true } }
    var onClose: (() -> Void)?
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var overClose = false { didSet { if overClose != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityRole(.radioButton)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        // Many tabs share the header's width: they narrow and their titles are cut, rather than run over the buttons.
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    var closeRect: NSRect { NSRect(x: bounds.width - 20, y: (bounds.height - 16) / 2, width: 16, height: 16) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; overClose = false }
    override func mouseMoved(with event: NSEvent) { overClose = closeRect.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseDown(with event: NSEvent) {
        if closeRect.contains(convert(event.locationInWindow, from: nil)) { onClose?() } else { super.mouseDown(with: event) }
    }
    override func otherMouseDown(with event: NSEvent) { onClose?() }

    var titleFont: NSFont { UI.Font.monoUI(12) }
    var titleColor: NSColor {
        let t = ChromeTheme.current(for: self)
        return isProduction ? t.poppy : (isActive ? t.text : t.secondaryText)
    }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: [.font: titleFont]).width) + 32, height: 24)
    }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if isActive || hovering {
            (isActive ? t.selectionWash : t.text.withAlphaComponent(0.06)).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill()
        }
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: titleColor, .paragraphStyle: cut]
        let height = ceil((title as NSString).size(withAttributes: attrs).height)
        (title as NSString).draw(in: NSRect(x: 10, y: (bounds.height - height) / 2, width: max(0, bounds.width - 32), height: height),
                                 withAttributes: attrs)
        guard hovering || isActive, let cross = FolioIcons.image("close", size: 12) else { return }
        if overClose {
            t.text.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: closeRect, xRadius: 4, yRadius: 4).fill()
        }
        let r = closeRect.insetBy(dx: 2, dy: 2)
        cross.tinted(overClose ? t.text : t.mutedText).draw(in: r)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
