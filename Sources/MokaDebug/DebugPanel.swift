import AppKit
import MokaCore

/// Maps F7/F8/F9/Shift-F8 to session actions. Returns true when the event was consumed.
public struct DebugKeyCommands {
    @MainActor
    public static func handle(_ event: NSEvent, session: DebugSession) -> Bool {
        guard case .paused = session.state else { return false }
        let shift = event.modifierFlags.contains(.shift)
        let others: NSEvent.ModifierFlags = [.command, .option, .control]
        if !event.modifierFlags.intersection(others).isEmpty { return false }
        switch event.keyCode {
        case 98 where !shift: session.stepInto(); return true     // F7
        case 100: shift ? session.stepOut() : session.stepOver(); return true // F8 / Shift-F8
        case 101 where !shift: session.resume(); return true      // F9
        default: return false
        }
    }
}

private final class VarNode {
    var v: DebugVariable
    var children: [VarNode]?
    var loading = false
    var placeholder = false
    init(_ v: DebugVariable) { self.v = v }
    static let loadingNode: VarNode = {
        let n = VarNode(DebugVariable(name: "loading…", fullName: "", type: ""))
        n.placeholder = true
        return n
    }()
}

private struct Watch { var expression: String; var result: String }

@MainActor
public final class DebugPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    public var onNavigate: ((String, Int) -> Void)?
    public var onRequestPathMappings: (() -> Void)?

    private let session: DebugSession
    private let listenButton = NSButton()
    private let resumeButton = NSButton()
    private let overButton = NSButton()
    private let intoButton = NSButton()
    private let outButton = NSButton()
    private let stopButton = NSButton()
    private let firstLineCheck = FlatToggleButton(title: "Break at first line", target: nil, action: nil)
    private let mappingsButton = FlatButton(title: "Path Mappings…", style: .secondary, size: .small, target: nil, action: nil)
    private let helpButton = NSButton()
    // Roast twins (resume, stop, path mappings, context tabs); `applyRoastToolbar()` shows one set and hides the other.
    private lazy var roastResumeButton = RoastButton(kind: .icon(.run, fallbackSymbol: "play.fill"), title: "", target: self, action: #selector(doResume))
    private lazy var roastStopButton = RoastButton(kind: .icon(.stop, fallbackSymbol: "stop.fill"), title: "", target: self, action: #selector(doStop))
    private lazy var roastMappingsButton = RoastButton(kind: .text(quiet: true), title: "Path Mappings…", target: self, action: #selector(openMappings))
    private let roastContextControl = QuietSegmentedControl(titles: ["Locals", "Superglobals", "Constants"])
    private var roastObserver: RoastAppearanceObserver?
    private let statusLabel = NSTextField(labelWithString: "Not listening")

    private let framesTable = NSTableView()
    private let contextControl = NSSegmentedControl(labels: ["Locals", "Superglobals", "Constants"], trackingMode: .selectOne, target: nil, action: nil)
    private let outline = NSOutlineView()
    private let evalBox = FieldTextBox(placeholder: "Evaluate… (↩)", height: UI.Control.regular)
    private var evalField: NSTextField { evalBox.field }
    private let watchTable = NSTableView()
    private let watchBox_ = FieldTextBox(placeholder: "Add watch (↩)", height: UI.Control.regular)
    private var watchField: NSTextField { watchBox_.field }
    private let console = NSTextView()

    private var frames: [StackFrame] = []
    private var roots: [VarNode] = []
    private var watches: [Watch] = []
    private var generation = 0
    private var projectRoot: String?

    public init(session: DebugSession) {
        self.session = session
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 320))
        build()
        let prevState = session.onStateChange
        session.onStateChange = { [weak self] s in prevState?(s); self?.stateChanged(s) }
        let prevOut = session.onOutput
        session.onOutput = { [weak self] t in prevOut?(t); self?.appendConsole(t) }
        stateChanged(session.state)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: Build

    private func configure(_ b: NSButton, symbol: String, fallback: String, tip: String, action: Selector) {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        if b.image == nil { b.title = fallback }
        b.toolTip = tip
        b.isBordered = false
        b.target = self; b.action = action
        b.imagePosition = .imageOnly
    }

    private func scroll(_ v: NSView) -> NSScrollView {
        let s = NSScrollView(); s.documentView = v; s.hasVerticalScroller = true; s.hasHorizontalScroller = false
        s.borderType = .noBorder; s.drawsBackground = false
        (v as? NSTableView)?.backgroundColor = .clear
        (v as? NSTextView)?.drawsBackground = false
        return s
    }

    private func column(_ id: String, _ title: String, width: CGFloat, min: CGFloat = 40) -> NSTableColumn {
        let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        c.title = title; c.width = width; c.minWidth = min
        return c
    }

    private func build() {
        configure(listenButton, symbol: "phone.connection", fallback: "Listen", tip: "Start/Stop Listening for PHP Debug Connections (port \(session.port))", action: #selector(toggleListen))
        listenButton.setButtonType(.pushOnPushOff)
        configure(resumeButton, symbol: "play.fill", fallback: "Resume", tip: "Resume Program (F9)", action: #selector(doResume))
        configure(overButton, symbol: "arrow.turn.down.right", fallback: "Over", tip: "Step Over (F8)", action: #selector(doOver))
        configure(intoButton, symbol: "arrow.down.to.line", fallback: "Into", tip: "Step Into (F7)", action: #selector(doInto))
        configure(outButton, symbol: "arrow.up.to.line", fallback: "Out", tip: "Step Out (⇧F8)", action: #selector(doOut))
        configure(stopButton, symbol: "stop.fill", fallback: "Stop", tip: "Stop (detach from the script)", action: #selector(doStop))
        firstLineCheck.target = self; firstLineCheck.action = #selector(firstLineChanged)
        firstLineCheck.state = session.breakOnFirstLine ? .on : .off
        mappingsButton.target = self; mappingsButton.action = #selector(openMappings)
        helpButton.bezelStyle = .helpButton; helpButton.title = ""
        helpButton.target = self; helpButton.action = #selector(showHelp(_:))
        helpButton.toolTip = "How to configure Xdebug"
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.textColor = UI.dynamic { $0.secondaryText }
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        roastResumeButton.toolTip = resumeButton.toolTip; roastStopButton.toolTip = stopButton.toolTip
        roastContextControl.onSelect = { [weak self] i in
            guard let self else { return }
            self.contextControl.selectedSegment = i
            self.contextChanged()
        }
        roastContextControl.setAccessibilityLabel("Variable scope")
        let bar = NSStackView(views: [listenButton, NSBox.separatorView(), resumeButton, roastResumeButton, overButton, intoButton, outButton, stopButton, roastStopButton,
                                      firstLineCheck, mappingsButton, roastMappingsButton, helpButton, statusLabel])
        bar.orientation = .horizontal; bar.spacing = 6; bar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        bar.setHuggingPriority(.defaultHigh, for: .vertical)

        // Frames
        framesTable.addTableColumn(column("frame", "Frames", width: 220))
        framesTable.headerView = NSTableHeaderView()
        framesTable.dataSource = self; framesTable.delegate = self
        framesTable.rowSizeStyle = .small
        let framesScroll = scroll(framesTable)

        // Variables
        contextControl.selectedSegment = 0
        contextControl.target = self; contextControl.action = #selector(contextChanged)
        contextControl.controlSize = .small
        outline.addTableColumn(column("name", "Name", width: 150))
        outline.addTableColumn(column("value", "Value", width: 220))
        outline.addTableColumn(column("type", "Type", width: 70))
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.dataSource = self; outline.delegate = self
        outline.rowSizeStyle = .small
        outline.target = self; outline.doubleAction = #selector(editValue)
        let varsBox = NSStackView(views: [contextControl, roastContextControl, scroll(outline)])
        varsBox.orientation = .vertical; varsBox.spacing = 4; varsBox.alignment = .leading
        varsBox.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 0, right: 0)
        varsBox.arrangedSubviews[2].setContentHuggingPriority(.defaultLow, for: .vertical)
        varsBox.arrangedSubviews[2].translatesAutoresizingMaskIntoConstraints = false
        varsBox.arrangedSubviews[2].widthAnchor.constraint(equalTo: varsBox.widthAnchor).isActive = true

        // Evaluate + watches
        for f in [evalField, watchField] { f.font = UI.Font.body() }
        evalField.target = self; evalField.action = #selector(runEval)
        watchField.target = self; watchField.action = #selector(addWatch)
        let removeWatch = ToolbarIconButton(symbol: "minus", tip: "Remove watch", target: self, action: #selector(removeSelectedWatch))
        let watchRow = NSStackView(views: [watchBox_, removeWatch]); watchRow.spacing = 4
        watchTable.addTableColumn(column("expr", "Watch", width: 110))
        watchTable.addTableColumn(column("result", "Value", width: 140))
        watchTable.dataSource = self; watchTable.delegate = self
        watchTable.rowSizeStyle = .small
        let watchBox = NSStackView(views: [evalBox, watchRow, scroll(watchTable)])
        watchBox.orientation = .vertical; watchBox.spacing = 4; watchBox.alignment = .leading
        watchBox.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 0, right: 4)
        for v in [evalBox, watchRow, watchBox.arrangedSubviews[2]] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: watchBox.widthAnchor, constant: -8).isActive = true
        }

        console.isEditable = false
        console.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) // font-sweep: allow debug console body
        console.textContainerInset = NSSize(width: 4, height: 4)
        console.isVerticallyResizable = true
        console.autoresizingMask = [.width]
        console.textColor = UI.dynamic { $0.text }
        let consoleScroll = scroll(console)

        let rightSplit = ThemedSplitView(); rightSplit.isVertical = false; rightSplit.dividerStyle = .thin
        rightSplit.addArrangedSubview(watchBox); rightSplit.addArrangedSubview(consoleScroll)
        let split = ThemedSplitView(); split.isVertical = true; split.dividerStyle = .thin
        split.addArrangedSubview(framesScroll); split.addArrangedSubview(varsBox); split.addArrangedSubview(rightSplit)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        split.setHoldingPriority(.defaultLow + 20, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow + 20, forSubviewAt: 2)
        for (v, w) in [(framesScroll as NSView, CGFloat(260)), (rightSplit, CGFloat(320))] {
            let c = v.widthAnchor.constraint(equalToConstant: w)
            c.priority = .defaultLow + 10
            c.isActive = true
        }

        let root = NSStackView(views: [bar, split])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        root.arrangedSubviews.last?.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.last?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.dropLast().forEach { $0.setContentHuggingPriority(.required, for: .vertical) }
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        split.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: leadingAnchor), root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.topAnchor.constraint(equalTo: topAnchor), root.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.widthAnchor.constraint(equalTo: root.widthAnchor),
            split.widthAnchor.constraint(equalTo: root.widthAnchor),
            framesScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
            varsBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            rightSplit.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
        roastObserver = RoastAppearanceObserver { [weak self] in self?.applyRoastToolbar() }
        applyRoastToolbar()
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); roastObserver?.appearanceChanged() }

    /// Shows the Roast buttons and quiet context tabs under a Roast theme and today's controls otherwise. Step buttons
    /// and the listen toggle have no matching enamel icon and stay as they are.
    func applyRoastToolbar() {
        let isRoast = IconCatalog.isRoast(for: self)
        for b in [resumeButton, stopButton, mappingsButton] as [NSView] { b.isHidden = isRoast }
        for b in [roastResumeButton, roastStopButton, roastMappingsButton] as [NSView] { b.isHidden = !isRoast }
        contextControl.isHidden = true   // kept only as the selection's store: every theme shows the quiet control
        roastContextControl.isHidden = false
        roastContextControl.select(max(0, contextControl.selectedSegment), notify: false)
        syncRoastEnabled()
    }

    private func syncRoastEnabled() {
        roastResumeButton.isEnabled = resumeButton.isEnabled
        roastStopButton.isEnabled = stopButton.isEnabled
    }

    /// Resume, stop and path mappings, whichever look is showing.
    var visibleActionButtonsForTesting: [NSButton] {
        [resumeButton, roastResumeButton, stopButton, roastStopButton, mappingsButton, roastMappingsButton].filter { !$0.isHidden }
    }
    var visibleContextControlForTesting: NSView { roastContextControl.isHidden ? contextControl : roastContextControl }

    // MARK: State

    private func stateChanged(_ s: DebugState) {
        listenButton.state = session.isListening ? .on : .off
        let paused: Bool = { if case .paused = s { return true }; return false }()
        resumeButton.isEnabled = paused; overButton.isEnabled = paused
        intoButton.isEnabled = paused; outButton.isEnabled = paused
        switch s {
        case .idle: statusLabel.stringValue = "Not listening"
        case .listening: statusLabel.stringValue = "Listening on port \(session.port)…"
        case .connected: statusLabel.stringValue = "Connected"
        case .running: statusLabel.stringValue = "Running…"
        case .paused(let p, let l): statusLabel.stringValue = "Paused at \(displayPath(p)):\(l + 1)"
        case .stopped: statusLabel.stringValue = "Session ended"
        case .failed(let m): statusLabel.stringValue = "Error: \(m)"
        }
        stopButton.isEnabled = { switch s { case .connected, .running, .paused: return true; default: return false } }()
        syncRoastEnabled()
        if paused {
            refreshAll()
            if case .paused(let p, let l) = s { onNavigate?(p, l) }
        } else if case .running = s {
            generation += 1
        } else if case .stopped = s { clearData() } else if case .idle = s { clearData() }
    }

    /// Optional: lets the status text show project-relative paths.
    public func setProjectRoot(_ path: String?) { projectRoot = path }

    private func displayPath(_ p: String) -> String {
        if let r = projectRoot, p.hasPrefix(r + "/") { return String(p.dropFirst(r.count + 1)) }
        return p
    }

    private func clearData() {
        generation += 1
        frames = []; roots = []
        framesTable.reloadData(); outline.reloadData()
        for i in watches.indices { watches[i].result = "" }
        watchTable.reloadData()
    }

    private func refreshAll() {
        generation += 1
        let gen = generation
        Task { @MainActor in
            do {
                let fs = try await session.stack()
                guard gen == generation else { return }
                frames = fs
                framesTable.reloadData()
                if !fs.isEmpty { framesTable.selectRowIndexes([0], byExtendingSelection: false) }
                await evaluateWatches(gen)
            } catch {
                if gen == generation { appendConsole("[debugger] \(error.localizedDescription)\n") }
            }
        }
    }

    private func currentFrame() -> Int {
        let r = framesTable.selectedRow
        return r >= 0 && r < frames.count ? frames[r].level : 0
    }

    private func reloadVariables() {
        let gen = generation
        let frame = currentFrame()
        let ctx = max(0, contextControl.selectedSegment)
        Task { @MainActor in
            do {
                let vs = try await session.variables(frame: frame, context: ctx)
                guard gen == generation else { return }
                roots = vs.map(VarNode.init)
                outline.reloadData()
            } catch {
                if gen == generation { roots = []; outline.reloadData() }
            }
        }
    }

    private func evaluateWatches(_ gen: Int) async {
        for i in watches.indices {
            let r: String
            do { r = try await session.evaluate(watches[i].expression, frame: 0).value ?? "" }
            catch { r = "<\(error.localizedDescription)>" }
            guard gen == generation, i < watches.count else { return }
            watches[i].result = r
        }
        watchTable.reloadData()
    }

    private func appendConsole(_ s: String) {
        let attr = NSAttributedString(string: s, attributes: [.font: console.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), // font-sweep: allow debug console body
                                                                .foregroundColor: NSColor.labelColor])
        console.textStorage?.append(attr)
        console.scrollToEndOfDocument(nil)
    }

    // MARK: Actions

    @objc private func toggleListen() {
        if session.isListening { session.stopListening() }
        else {
            do { try session.startListening() }
            catch { statusLabel.stringValue = "Error: \(error.localizedDescription)"; listenButton.state = .off }
        }
        stateChanged(session.state)
    }
    @objc private func doResume() { session.resume() }
    @objc private func doOver() { session.stepOver() }
    @objc private func doInto() { session.stepInto() }
    @objc private func doOut() { session.stepOut() }
    @objc private func doStop() { session.stop() }
    @objc private func firstLineChanged() { session.breakOnFirstLine = firstLineCheck.state == .on }
    @objc private func openMappings() { onRequestPathMappings?() }
    @objc private func contextChanged() { reloadVariables() }

    @objc private func runEval() {
        let e = evalField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty else { return }
        let frame = currentFrame()
        Task { @MainActor in
            do {
                let v = try await session.evaluate(e, frame: frame)
                appendConsole("> \(e)\n\(v.value ?? "")\n")
            } catch { appendConsole("> \(e)\n\(error.localizedDescription)\n") }
        }
    }

    @objc private func addWatch() {
        let e = watchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty else { return }
        watches.append(Watch(expression: e, result: ""))
        watchField.stringValue = ""
        watchTable.reloadData()
        if case .paused = session.state { Task { @MainActor in await evaluateWatches(generation) } }
    }

    @objc private func removeSelectedWatch() {
        let r = watchTable.selectedRow
        guard r >= 0, r < watches.count else { return }
        watches.remove(at: r); watchTable.reloadData()
    }

    @objc private func editValue() {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? VarNode, !node.placeholder,
              outline.clickedColumn == 1, !node.v.hasChildren else { return }
        guard let r = FormPanel(title: "Set value of \(node.v.fullName)", fields: [.text("Value", initial: node.v.value ?? "")],
                                confirm: "Set").runModal() else { return }
        let value = r[0]
        let frame = currentFrame()
        Task { @MainActor in
            do {
                try await session.setValue(node.v, to: value, frame: frame)
                reloadVariables()
            } catch { appendConsole("[debugger] \(error.localizedDescription)\n") }
        }
    }

    @objc private func showHelp(_ sender: NSButton) {
        let pop = NSPopover(); pop.behavior = .transient
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        tv.isEditable = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) // font-sweep: allow debug variables body
        tv.string = Self.helpText(port: session.port)
        tv.textContainerInset = NSSize(width: 8, height: 8)
        let vc = NSViewController(); vc.view = scroll(tv)
        vc.view.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        pop.contentViewController = vc
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    static func helpText(port: Int) -> String {
        """
        How to configure Xdebug 3

        php.ini (or conf.d/xdebug.ini):

          zend_extension=xdebug
          xdebug.mode=debug
          xdebug.start_with_request=trigger
          xdebug.client_host=127.0.0.1          ; local PHP
          ; xdebug.client_host=host.docker.internal   ; PHP inside Docker
          xdebug.client_port=\(port)

        Start listening here (phone button), set breakpoints in the editor
        and trigger a request:

        - Web: send the XDEBUG_TRIGGER cookie/GET/POST parameter, or use a
          browser extension (Xdebug helper) that sets the XDEBUG_SESSION cookie.
        - CLI: XDEBUG_SESSION=1 php script.php
          (or: XDEBUG_TRIGGER=1 php artisan ...)

        Docker: add a path mapping, e.g. /var/www/html -> your project folder,
        with "Path Mappings…". Use xdebug.start_with_request=yes to debug every
        request without a trigger.
        """
    }

    // MARK: Key equivalents

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if DebugKeyCommands.handle(event, session: session) { return true }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Table views (frames / watches)

    private func label(_ text: String, id: String, tip: String? = nil) -> NSTableCellView {
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: text)
        tf.lineBreakMode = .byTruncatingTail
        tf.font = UI.Font.ui(11)
        tf.toolTip = tip ?? text
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf); cell.textField = tf
        NSLayoutConstraint.activate([tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                     tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                     tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === framesTable ? frames.count : watches.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === framesTable {
            let f = frames[row]
            let file = (f.path as NSString).lastPathComponent
            return label("\(f.function)  \(file):\(f.line + 1)", id: "frame", tip: "\(f.path):\(f.line + 1)")
        }
        let w = watches[row]
        return label(tableColumn?.identifier.rawValue == "expr" ? w.expression : w.result, id: "w")
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard (notification.object as? NSTableView) === framesTable else { return }
        let r = framesTable.selectedRow
        guard r >= 0, r < frames.count else { return }
        reloadVariables()
        let f = frames[r]
        onNavigate?(f.path, f.line)
    }

    // MARK: Outline

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? VarNode else { return roots.count }
        if let c = n.children { return c.count }
        return n.v.hasChildren ? 1 : 0
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? VarNode else { return roots[index] }
        return n.children?[index] ?? VarNode.loadingNode
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? VarNode)?.v.hasChildren ?? false
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? VarNode else { return nil }
        let v = n.v
        switch tableColumn?.identifier.rawValue {
        case "name": return label(v.name, id: "n")
        case "value": return label(v.value ?? "", id: "v")
        default: return label(v.className ?? v.type, id: "t")
        }
    }

    public func outlineViewItemWillExpand(_ notification: Notification) {
        guard let n = notification.userInfo?["NSObject"] as? VarNode, n.children == nil, !n.loading else { return }
        n.loading = true
        let gen = generation
        let frame = currentFrame()
        Task { @MainActor in
            let kids = (try? await session.children(of: n.v, frame: frame)) ?? []
            guard gen == generation else { return }
            n.children = kids.map(VarNode.init)
            n.loading = false
            outline.reloadItem(n, reloadChildren: true)
        }
    }
}

private extension NSBox {
    static func separatorView() -> NSBox {
        let b = NSBox(); b.boxType = .separator
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 1).isActive = true
        b.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return b
    }
}
