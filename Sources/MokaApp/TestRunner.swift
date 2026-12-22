import AppKit
import MokaCore

// MARK: - JUnit model & parser

final class TestNode: NSObject {
    enum Status: Int { case passed, failed, error, skipped, running }
    let name: String
    var testClass: String?
    var file: String?
    var line: Int?
    var time: Double = 0
    var status: Status = .passed
    var message: String?
    var details: String?
    var children: [TestNode] = []
    var isSuite: Bool { !children.isEmpty || isSuiteFlag }
    var isSuiteFlag = false

    init(name: String) { self.name = name }

    /// Aggregated status for suites (failure wins).
    var aggregate: Status {
        guard isSuite else { return status }
        let s = children.map(\.aggregate)
        if s.contains(.error) { return .error }
        if s.contains(.failed) { return .failed }
        if !s.isEmpty && s.allSatisfy({ $0 == .skipped }) { return .skipped }
        return .passed
    }

    var leaves: [TestNode] { isSuite ? children.flatMap(\.leaves) : [self] }
}

/// Parses JUnit XML as written by PHPUnit, Pest and pytest.
final class JUnitParser: NSObject, XMLParserDelegate {
    private var stack: [TestNode] = []
    private var roots: [TestNode] = []
    private var currentCase: TestNode?
    private var text = ""
    private var failureType: String?

    static func parse(_ data: Data) -> [TestNode] {
        let p = JUnitParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        // Collapse a single anonymous top suite (PHPUnit writes <testsuites><testsuite name=""> wrappers).
        var r = p.roots
        while r.count == 1, r[0].isSuite, r[0].name.isEmpty || r[0].name.hasSuffix(".xml") || r[0].name == "pytest" { r = r[0].children }
        return r
    }

    func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        switch el {
        case "testsuite":
            let n = TestNode(name: a["name"] ?? "")
            n.isSuiteFlag = true
            n.file = a["file"]
            n.time = Double(a["time"] ?? "") ?? 0
            if let parent = stack.last { parent.children.append(n) } else { roots.append(n) }
            stack.append(n)
        case "testcase":
            let n = TestNode(name: a["name"] ?? "?")
            n.testClass = a["classname"] ?? a["class"]
            n.file = a["file"]
            n.line = Int(a["line"] ?? "")
            n.time = Double(a["time"] ?? "") ?? 0
            if let parent = stack.last { parent.children.append(n) } else { roots.append(n) }
            currentCase = n
        case "failure", "error":
            currentCase?.status = el == "failure" ? .failed : .error
            currentCase?.message = a["message"]
            failureType = a["type"]
            text = ""
        case "skipped":
            currentCase?.status = .skipped
            currentCase?.message = a["message"]
        case "system-out", "system-err":
            text = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName: String?) {
        switch el {
        case "testsuite": _ = stack.popLast()
        case "testcase": currentCase = nil
        case "failure", "error":
            currentCase?.details = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentCase?.message == nil || currentCase?.message?.isEmpty == true {
                // PHPUnit 10+: first line is "Class::method", the reason follows.
                let lines = (currentCase?.details ?? "").components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let reason = lines.first { !$0.contains("::") || $0.contains(" ") }
                currentCase?.message = reason ?? failureType
            }
        default: break
        }
    }

    /// First "file:line" inside the project found in a failure trace (more useful than the test's own line).
    static func failureLocation(_ details: String?, root: String) -> (String, Int)? {
        guard let details else { return nil }
        for line in details.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let colon = t.range(of: ":", options: .backwards), let n = Int(t[colon.upperBound...]) else { continue }
            var path = String(t[..<colon.lowerBound])
            if !path.hasPrefix("/") { path = root + "/" + path }
            guard FileManager.default.fileExists(atPath: path) else { continue }
            path = canonicalPath(path)
            if path.hasPrefix(canonicalPath(root) + "/"), !path.contains("/vendor/") { return (path, n - 1) }
        }
        return nil
    }
}

// MARK: - Runner

struct TestCommand {
    var executable: String
    var arguments: [String]
    var junitPath: String
    var display: String
    var framework: String
}

enum TestCommandBuilder {
    /// Builds the command for PHPUnit / Pest / pytest. `filter` narrows to a test name; `file` to a file.
    static func build(root: String, file: String?, filter: String?, python: Bool) -> TestCommand? {
        let junit = NSTemporaryDirectory() + "moka-junit-\(UUID().uuidString).xml"
        let fm = FileManager.default
        if python {
            guard let exe = Shell.which("pytest") else { return nil }
            var args = ["--junitxml=\(junit)", "-q"]
            if let file { args.append(file) }
            if let filter { args += ["-k", filter] }
            return TestCommand(executable: exe, arguments: args, junitPath: junit, display: "pytest " + args.dropFirst().joined(separator: " "), framework: "pytest")
        }
        let candidates = [("vendor/bin/pest", "Pest"), ("vendor/bin/phpunit", "PHPUnit"), ("bin/phpunit", "PHPUnit")]
        guard let (bin, name) = candidates.first(where: { fm.fileExists(atPath: root + "/" + $0.0) }) else { return nil }
        var args = [bin, "--log-junit", junit, "--colors=never"]
        if let file { args.append(file) }
        if let filter { args += ["--filter", filter] }
        return TestCommand(executable: Shell.which("php") ?? "php", arguments: args, junitPath: junit,
                           display: ([bin] + args.dropFirst(3)).joined(separator: " "), framework: name)
    }
}

// MARK: - Panel

@MainActor
final class TestResultsPanel: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onOpen: ((String, Int) -> Void)?
    var onRerun: ((_ failedOnly: Bool) -> Void)?
    var onStop: (() -> Void)?

    private(set) var roots: [TestNode] = []
    private let outline = NSOutlineView()
    private let output = NSTextView()
    private let summary = NSTextField(labelWithString: "")
    private let summaryIcon = NSImageView()
    private let progress = MokaLoadingView()
    private lazy var rerunButton = FolioIconButton(symbol: "arrow.clockwise", tip: "Rerun", target: self, action: #selector(rerunAll))
    private lazy var rerunFailedButton = FolioIconButton(symbol: "arrow.uturn.backward.circle", tip: "Rerun Failed Tests",
                                                         target: self, action: #selector(rerunFailed))
    private lazy var stopButton = FolioIconButton(symbol: "stop", tip: "Stop", target: self, action: #selector(stop))
    private let empty = EmptyState(symbol: "play", title: "No tests run yet",
                                   hint: "Run All Tests, or Run Test at Cursor (⌃⇧R) with the caret in a test.",
                                   action: RoastButton.folio("Run All Tests", .secondary, compact: true, target: nil, action: #selector(ProjectActions.runAllTests(_:))))
    private var split: PaneSplitView!
    private var root = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        topBorder = true
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.widthAnchor.constraint(equalToConstant: 18).isActive = true
        progress.heightAnchor.constraint(equalToConstant: 18).isActive = true
        progress.isHidden = true
        summaryIcon.isHidden = true
        summary.font = UI.Font.ui(12, .medium)
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let status = NSStackView(views: [progress, summaryIcon, summary])
        status.spacing = 6
        let bar = ToolbarRow(left: [rerunButton, rerunFailedButton, stopButton, FolioGap(8), status], border: true)
        bar.fill = { $0.editor }

        let col = NSTableColumn(identifier: .init("t"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.rowHeight = 30   // the file tree's row height
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(selected)
        outline.doubleAction = #selector(openSelected)
        let treeScroll = NSScrollView(); treeScroll.documentView = outline; treeScroll.hasVerticalScroller = true
        treeScroll.drawsBackground = false

        output.isEditable = false
        output.font = UI.Font.monoUI(12)
        output.textContainerInset = NSSize(width: 14, height: 10)
        let outScroll = NSTextView.scrollableTextView()
        outScroll.documentView = output
        outScroll.drawsBackground = false
        output.drawsBackground = false
        output.textColor = UI.dynamic { $0.text }
        output.isVerticallyResizable = true
        output.autoresizingMask = [.width]

        split = PaneSplitView(sideBySide: true, position: .first(380))
        split.minimums = (180, 200)
        split.remember(as: "tests.list")
        split.setPanes(treeScroll, outScroll)

        for v in [bar, split!] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 1), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: bar.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        empty.center(in: split, of: self)
        split.isHidden = true
        updateButtons()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var isRunning = false {
        didSet {
            progress.isHidden = !isRunning
            if isRunning { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
            updateButtons()
        }
    }

    /// Only what can be done now: stop while running, the failed ones once some failed.
    private func updateButtons() {
        stopButton.isEnabled = isRunning
        rerunButton.isEnabled = !isRunning && empty.isHidden   // there is a run to repeat
        rerunFailedButton.isEnabled = !isRunning && !failedTestNames.isEmpty
    }

    func begin(command: String, root: String) {
        self.root = root
        empty.isHidden = true
        split.isHidden = false
        summaryIcon.isHidden = true
        roots = []
        outline.reloadData()
        output.string = "$ \(command)\n"
        summary.stringValue = "Running…"
        summary.textColor = UI.dynamic { $0.secondaryText }
        isRunning = true
    }

    func appendOutput(_ s: String) {
        output.textStorage?.append(NSAttributedString(string: s, attributes: [.font: output.font!, .foregroundColor: UI.dynamic { $0.text }]))
        output.scrollToEndOfDocument(nil)
    }

    func finish(roots: [TestNode], exitCode: Int32, elapsed: Double) {
        self.roots = roots
        isRunning = false
        outline.reloadData()
        let leaves = roots.flatMap(\.leaves)
        let failed = leaves.filter { $0.status == .failed || $0.status == .error }.count
        let skipped = leaves.filter { $0.status == .skipped }.count
        let passed = leaves.count - failed - skipped
        if leaves.isEmpty {
            summary.stringValue = exitCode == 0 ? "No tests found" : "Test run failed (exit \(exitCode)), see output"
            summary.textColor = exitCode == 0 ? UI.dynamic { $0.secondaryText } : UI.Status.danger
        } else {
            let (symbol, color) = Self.mark(for: failed == 0 ? .passed : .failed)
            summaryIcon.image = FolioIconButton.glyph(symbol, size: 13)
            summaryIcon.contentTintColor = color
            summaryIcon.isHidden = false
            summary.stringValue = "\(passed) passed\(failed > 0 ? ", \(failed) failed" : "")\(skipped > 0 ? ", \(skipped) skipped" : "") · \(String(format: "%.2f", elapsed)) s"
            summary.textColor = failed == 0 ? UI.Status.success : UI.Status.danger
        }
        // Expand failing suites; collapse when everything passed.
        for r in roots where r.aggregate == .failed || r.aggregate == .error || roots.count == 1 {
            outline.expandItem(r, expandChildren: true)
        }
        if let firstFail = leaves.first(where: { $0.status == .failed || $0.status == .error }) {
            let row = outline.row(forItem: firstFail)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false); outline.scrollRowToVisible(row); selected() }
        }
    }

    var failedTestNames: [String] {
        roots.flatMap(\.leaves).filter { $0.status == .failed || $0.status == .error }.map { $0.name.components(separatedBy: " ").first ?? $0.name }
    }

    @objc private func rerunAll() { onRerun?(false) }
    @objc private func rerunFailed() { onRerun?(true) }
    @objc private func stop() { onStop?() }

    var emptyForTesting: EmptyState { empty }
    var enabledForTesting: (rerun: Bool, failed: Bool, stop: Bool) { (rerunButton.isEnabled, rerunFailedButton.isEnabled, stopButton.isEnabled) }

    @objc private func selected() {
        guard let n = outline.item(atRow: outline.selectedRow) as? TestNode else { return }
        if let d = n.details ?? n.message {
            output.string = "\(n.testClass.map { $0 + "::" } ?? "")\(n.name)\n\n\(d)\n"
        }
    }

    @objc private func openSelected() {
        guard let n = outline.item(atRow: outline.clickedRow) as? TestNode else { return }
        if let (p, l) = JUnitParser.failureLocation(n.details, root: root) { onOpen?(p, l); return }
        if let f = n.file {
            let path = f.hasPrefix("/") ? f : root + "/" + f
            onOpen?(path, max(0, (n.line ?? 1) - 1))
        }
    }

    // MARK: Outline

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? TestNode)?.children.count ?? roots.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? TestNode)?.children[index] ?? roots[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? TestNode)?.isSuite ?? false }
    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }

    /// A test's line mark (Folio icons where the kit has one) and its ink: meadow passed, poppy failed, quiet otherwise.
    static func mark(for status: TestNode.Status) -> (symbol: String, color: NSColor) {
        switch status {
        case .passed: return ("checkmark.circle", UI.Status.success)
        case .failed, .error: return ("xmark", UI.Status.danger)
        case .skipped: return ("minus.circle", UI.Status.neutral)
        case .running: return ("clock", UI.Status.neutral)
        }
    }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? TestNode else { return nil }
        let (symbol, color) = Self.mark(for: n.aggregate)
        let icon = NSImageView(image: FolioIconButton.glyph(symbol, size: 15) ?? NSImage())
        icon.contentTintColor = color
        let title = n.name.isEmpty ? (n.testClass ?? "Tests") : (n.name as NSString).lastPathComponent
        let label = NSTextField(labelWithString: title)
        label.font = UI.Font.ui(UI.Font.base, n.isSuite ? .medium : .regular)
        label.textColor = UI.dynamic { $0.text }
        label.lineBreakMode = .byTruncatingTail
        let time = NSTextField(labelWithString: n.time > 0 ? String(format: "%.0f ms", n.time * 1000) : "")
        time.font = UI.Font.monoUI(11)
        time.textColor = UI.dynamic { $0.mutedText }
        let v = NSTableCellView()
        for x in [icon, label, time] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            time.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
            time.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4), time.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.toolTip = n.message
        return v
    }
}

// MARK: - Controller glue

extension ProjectWindowController {
    /// - Parameter remember: false for a run of only the failed tests, so that Rerun still means the whole run.
    func runTestsWithResults(file: String?, filter: String?, python: Bool, remember: Bool = true) {
        let root = current.path
        guard let cmd = TestCommandBuilder.build(root: root, file: file.map(relativePath), filter: filter, python: python) else {
            let a = NSAlert()
            a.messageText = "No test runner found"
            a.informativeText = python ? "Install pytest (pip install pytest)." : "Moka looks for vendor/bin/pest, vendor/bin/phpunit or bin/phpunit. Run composer install first."
            a.runInStyle()
            return
        }
        if remember { lastTestRun = (file, filter, python) }
        let panel = testsPanel
        setBottomTool(.tests)
        panel.begin(command: cmd.display, root: root)
        testProcess?.terminate()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd.executable.hasPrefix("/") ? cmd.executable : (Shell.which(cmd.executable) ?? cmd.executable))
        p.arguments = cmd.arguments
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        var env = Shell.environment
        env["NO_COLOR"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            let s = String(decoding: d, as: UTF8.self)
            // A run that another one replaced has nothing more to say to the panel.
            DispatchQueue.main.async { if self.testProcess === p { panel.appendOutput(s) } }
        }
        let started = Date()
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let data = FileManager.default.contents(atPath: cmd.junitPath) ?? Data()
            try? FileManager.default.removeItem(atPath: cmd.junitPath)
            let code = proc.terminationStatus
            DispatchQueue.main.async {
                guard self.testProcess === proc else { return }
                panel.finish(roots: JUnitParser.parse(data), exitCode: code, elapsed: Date().timeIntervalSince(started))
                self.testProcess = nil
            }
        }
        testProcess = p
        do { try p.run() } catch {
            testProcess = nil
            panel.appendOutput("Failed to start: \(error.localizedDescription)\n")
            panel.finish(roots: [], exitCode: -1, elapsed: 0)
        }
    }

    var testsPanel: TestResultsPanel {
        if let t = testResultsPanel { return t }
        let t = TestResultsPanel()
        t.onOpen = { [weak self] path, line in self?.openFile(path, line: line) }
        t.onStop = { [weak self] in self?.testProcess?.terminate() }
        t.onRerun = { [weak self] failedOnly in
            guard let self, let last = self.lastTestRun else { return }
            if failedOnly {
                let names = t.failedTestNames
                guard !names.isEmpty else { return }
                let filter = names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
                self.runTestsWithResults(file: last.file, filter: last.python ? names.joined(separator: " or ") : filter, python: last.python, remember: false)
            } else {
                self.runTestsWithResults(file: last.file, filter: last.filter, python: last.python)
            }
        }
        testResultsPanel = t
        return t
    }
}

extension ProjectWindowController {
    @objc func showTestsTool(_ sender: Any?) { toggleBottomTool(.tests) }
}
