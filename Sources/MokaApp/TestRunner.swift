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
    var onClose: (() -> Void)?

    private(set) var roots: [TestNode] = []
    private let outline = NSOutlineView()
    private let output = NSTextView()
    private let summary = NSTextField(labelWithString: "No tests run yet")
    private let progress = NSProgressIndicator()
    private let rerunButton = NSButton()
    private let rerunFailedButton = NSButton()
    private let stopButton = NSButton()
    private var root = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        topBorder = true
        func button(_ symbol: String, _ tip: String, _ sel: Selector) -> NSButton {
            ToolbarIconButton(symbol: symbol, tip: tip, target: self, action: sel)
        }
        let rr = button("arrow.clockwise", "Rerun", #selector(rerunAll)); rerunButton.image = rr.image
        let rf = button("arrow.uturn.backward.circle", "Rerun Failed Tests", #selector(rerunFailed))
        let st = button("stop", "Stop", #selector(stop))
        let close = button("xmark", "Close", #selector(closeTapped))
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        summary.font = UI.Font.ui(12, .medium)
        close.isHidden = true   // the tool window header has the hide button
        let bar = NSStackView(views: [rr, rf, st, progress, summary])
        bar.spacing = 6
        bar.setCustomSpacing(12, after: progress)
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)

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

        let split = ThemedSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(treeScroll)
        split.addArrangedSubview(outScroll)
        treeScroll.widthAnchor.constraint(equalToConstant: 360).priority = .defaultLow + 10
        (treeScroll.widthAnchor.constraint(equalToConstant: 360)).isActive = false

        for v in [bar, split, close] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let w = treeScroll.widthAnchor.constraint(equalToConstant: 380); w.priority = .defaultLow + 10; w.isActive = true
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 1), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            close.centerYAnchor.constraint(equalTo: bar.centerYAnchor), close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            split.topAnchor.constraint(equalTo: bar.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        _ = st; stopButton.isHidden = true; rerunFailedButton.isHidden = true; _ = rf
    }
    required init?(coder: NSCoder) { fatalError() }

    func begin(command: String, root: String) {
        self.root = root
        roots = []
        outline.reloadData()
        output.string = "$ \(command)\n"
        summary.stringValue = "Running…"
        summary.textColor = UI.dynamic { $0.secondaryText }
        progress.startAnimation(nil)
    }

    func appendOutput(_ s: String) {
        output.textStorage?.append(NSAttributedString(string: s, attributes: [.font: output.font!, .foregroundColor: NSColor.textColor]))
        output.scrollToEndOfDocument(nil)
    }

    func finish(roots: [TestNode], exitCode: Int32, elapsed: Double) {
        progress.stopAnimation(nil)
        self.roots = roots
        outline.reloadData()
        let leaves = roots.flatMap(\.leaves)
        let failed = leaves.filter { $0.status == .failed || $0.status == .error }.count
        let skipped = leaves.filter { $0.status == .skipped }.count
        let passed = leaves.count - failed - skipped
        if leaves.isEmpty {
            summary.stringValue = exitCode == 0 ? "No tests found" : "Test run failed (exit \(exitCode)), see output"
            summary.textColor = exitCode == 0 ? UI.dynamic { $0.secondaryText } : UI.Status.danger
        } else {
            summary.stringValue = "\(failed == 0 ? "✓" : "✕") \(passed) passed\(failed > 0 ? ", \(failed) failed" : "")\(skipped > 0 ? ", \(skipped) skipped" : "") · \(String(format: "%.2f", elapsed)) s"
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
    @objc private func closeTapped() { onClose?() }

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
        let icon = NSImageView(image: FolioIcons.image(forSymbol: symbol, pointSize: 12)
                               ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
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
    func runTestsWithResults(file: String?, filter: String?, python: Bool) {
        let root = current.path
        guard let cmd = TestCommandBuilder.build(root: root, file: file.map(relativePath), filter: filter, python: python) else {
            let a = NSAlert()
            a.messageText = "No test runner found"
            a.informativeText = python ? "Install pytest (pip install pytest)." : "Moka looks for vendor/bin/pest, vendor/bin/phpunit or bin/phpunit. Run composer install first."
            a.runModal()
            return
        }
        lastTestRun = (file, filter, python)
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
            DispatchQueue.main.async { panel.appendOutput(s) }
        }
        let started = Date()
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let data = FileManager.default.contents(atPath: cmd.junitPath) ?? Data()
            try? FileManager.default.removeItem(atPath: cmd.junitPath)
            let code = proc.terminationStatus
            DispatchQueue.main.async {
                panel.finish(roots: JUnitParser.parse(data), exitCode: code, elapsed: Date().timeIntervalSince(started))
                self.testProcess = nil
            }
        }
        do { try p.run(); testProcess = p } catch { panel.appendOutput("Failed to start: \(error.localizedDescription)\n") }
    }

    var testsPanel: TestResultsPanel {
        if let t = testResultsPanel { return t }
        let t = TestResultsPanel()
        t.onOpen = { [weak self] path, line in self?.openFile(path, line: line) }
        t.onClose = { [weak self] in self?.setBottomTool(nil) }
        t.onStop = { [weak self] in self?.testProcess?.terminate() }
        t.onRerun = { [weak self] failedOnly in
            guard let self, let last = self.lastTestRun else { return }
            if failedOnly {
                let names = t.failedTestNames
                guard !names.isEmpty else { return }
                let filter = names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
                self.runTestsWithResults(file: last.file, filter: last.python ? names.joined(separator: " or ") : filter, python: last.python)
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
