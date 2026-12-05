import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore

/// A strip at the top of a detail view: content on the left, controls on the right.
@MainActor private func detailBar(_ left: [NSView], _ right: [NSView]) -> NSStackView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.init(1), for: .horizontal)
    let bar = NSStackView(views: left + [spacer] + right)
    bar.orientation = .horizontal
    bar.alignment = .centerY
    bar.spacing = 8
    bar.edgeInsets = NSEdgeInsets(top: 6, left: 16, bottom: 6, right: 12)
    bar.translatesAutoresizingMaskIntoConstraints = false
    return bar
}

@MainActor private func pin(_ v: NSView, to host: NSView) {
    v.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(v)
    NSLayoutConstraint.activate([
        v.topAnchor.constraint(equalTo: host.topAnchor), v.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        v.leadingAnchor.constraint(equalTo: host.leadingAnchor), v.trailingAnchor.constraint(equalTo: host.trailingAnchor),
    ])
}

/// "design-review · pass 2": the node's title and the pass of its innermost repeat.
@MainActor private func executionCaption(_ title: String, key: String) -> String {
    WorkflowStyle.passes(in: key).last.map { "\(title) · pass \($0.pass)" } ?? title
}

// MARK: - Step

/// A step execution: Output (rendered Markdown), Prompt (as sent, monospaced), Transcript (the live session view) and
/// Files (the run's changed files against its base commit, in the review diff viewer), and "Open in Agents ↗".
@MainActor final class StepDetailView: NSView, NSTextViewDelegate {
    enum Tab: Int { case output, prompt, transcript, files }
    private static let titles = ["Output", "Prompt", "Transcript", "Files"]

    var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    var makeSessionView: ((UUID) -> NSView?)?

    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let git: WorkflowGit
    private let tabBar = FlatTabBar(titles: StepDetailView.titles)
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let errorLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.red)
    private let openButton = FlatButton(title: "Open in Agents ↗", style: .secondary, size: .small, target: nil, action: nil)
    private let body = NSView()
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private let outputText = StepDetailView.textView()
    private let promptText = StepDetailView.textView()
    private lazy var outputScroll = StepDetailView.scroll(outputText)
    private lazy var promptScroll = StepDetailView.scroll(promptText)
    private let changesView = ReviewChangesListView(frame: .zero)
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    private var output: String?
    private var prompt: String?
    private var sessionViews: [UUID: NSView] = [:]
    private(set) var shownSessionView: NSView?
    private var filesSignature = ""
    private var loadToken = 0
    private(set) var changedFiles: [String] = []

    init(runner: WorkflowRunner, git: WorkflowGit, runID: UUID, key: String, title: String) {
        self.runner = runner
        self.git = git
        self.runID = runID
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(run: WorkflowRun, execution: NodeExecution?) {
        let changed = execution != self.execution || self.run == nil
        self.run = run
        self.execution = execution
        if changed {
            output = execution?.hasOutput == true ? runner.output(runID, key: key) : nil
            prompt = runner.prompt(runID, key: key)
            outputText.textStorage?.setAttributedString(output.map {
                MarkdownRenderer.render($0, font: RV.sans(UI.Font.base), codeFont: RV.mono(UI.Font.body))
            } ?? NSAttributedString())
            promptText.string = prompt ?? ""
            errorLabel.stringValue = execution?.error ?? ""
            errorLabel.isHidden = execution?.error == nil
            openButton.isHidden = execution?.sessionID == nil
        }
        applyTab()
    }

    func selectTab(_ i: Int) { tabBar.select(i) }

    // MARK: Test hooks

    var tabTitles: [String] { Self.titles }
    var selectedTab: Int { tabBar.selectedIndex }
    var caption: String { captionLabel.stringValue }
    var shownOutput: String { outputText.string }
    var shownPrompt: String { promptText.string }
    var promptFont: NSFont? { promptText.font }
    func tapOpenInAgents() { openTapped() }

    // MARK: Tabs

    private func applyTab() {
        let tab = Tab(rawValue: tabBar.selectedIndex) ?? .output
        outputScroll.isHidden = tab != .output || output == nil
        promptScroll.isHidden = tab != .prompt || prompt == nil
        changesView.isHidden = tab != .files
        if tab == .transcript { showSession() }
        shownSessionView?.isHidden = tab != .transcript
        if tab == .files { refreshFiles() }

        let message: String?
        switch tab {
        case .output where output == nil:
            message = execution?.state == .running || execution?.state == .needsUser ? "The step is working on it…"
                : execution?.hasOutput == false && execution?.state == .done ? "This step's output is not captured."
                : "No output yet."
        case .prompt where prompt == nil: message = "The step has not started yet."
        case .transcript where shownSessionView == nil:
            message = execution?.sessionID == nil ? "The step has no session yet." : "Open the session in Agents to see its transcript."
        default: message = nil
        }
        placeholder.stringValue = message ?? ""
        placeholder.isHidden = message == nil
    }

    private func showSession() {
        let sid = execution?.sessionID
        if let shown = shownSessionView, sid.flatMap({ sessionViews[$0] }) === shown { return }
        shownSessionView?.removeFromSuperview()
        shownSessionView = nil
        guard let sid, let view = sessionViews[sid] ?? makeSessionView?(sid) else { return }
        sessionViews[sid] = view
        pin(view, to: body)
        shownSessionView = view
    }

    /// Reloads the changed files when the run moved on, not on every refresh.
    private func refreshFiles() {
        guard let run, let worktree = run.worktree else {
            changesView.update(diff: nil, findings: [], message: "The run has no worktree.")
            return
        }
        let signature = "\(run.status)|\(run.events.count)"
        guard signature != filesSignature else { return }
        filesSignature = signature
        loadToken += 1
        let token = loadToken
        let git = git
        let base = run.baseCommit
        changesView.loadContents = { file in await git.fileVersions(base: base, worktree: worktree, path: file.path) }
        changesView.onOpenFile = { [weak self] path, line in
            self?.onOpenFile?((worktree as NSString).appendingPathComponent(path), max(1, line))
        }
        Task { [weak self] in
            let files = await git.changedFiles(base: base, worktree: worktree)
            guard let self, token == self.loadToken else { return }
            self.changedFiles = files.map(\.path)
            let diff = ReviewDiff(files: files.map {
                ReviewDiffFile(oldPath: $0.path, newPath: $0.path, hunks: [], additions: $0.additions, deletions: $0.deletions,
                               isNew: $0.status == "A", isDeleted: $0.status == "D", isRenamed: false, isBinary: false,
                               section: "")
            })
            self.changesView.update(diff: diff, findings: [], message: files.isEmpty ? "No files changed yet." : nil)
            self.tabBar.setTitle(files.isEmpty ? "Files" : "Files · \(files.count)", at: Tab.files.rawValue)
        }
    }

    @objc private func openTapped() { if let sid = execution?.sessionID { onOpenSession?(sid) } }

    /// File links in the output open in the editor (paths relative to the run's worktree).
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, let target = MarkdownRenderer.fileTarget(from: url) else { return false }
        let path = target.path.hasPrefix("/") ? target.path
            : ((run?.worktree ?? "") as NSString).appendingPathComponent(target.path)
        onOpenFile?(path, target.line)
        return true
    }

    // MARK: Layout

    private static func textView() -> NSTextView {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 16, height: 14)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        return text
    }

    private static func scroll(_ text: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        return scroll
    }

    private func build() {
        outputText.delegate = self
        promptText.font = RV.mono(UI.Font.body)
        promptText.textColor = RV.text
        openButton.target = self
        openButton.action = #selector(openTapped)
        openButton.isHidden = true
        errorLabel.isHidden = true
        tabBar.onSelect = { [weak self] _ in self?.applyTab() }
        let bar = detailBar([captionLabel], [openButton])
        let column = NSStackView(views: [tabBar, bar, errorLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        for v in [tabBar, bar] as [NSView] { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        errorLabel.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -32).isActive = true
        column.setCustomSpacing(4, after: bar)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: column.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for v in [outputScroll, promptScroll, changesView] as [NSView] { pin(v, to: body) }
        body.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
}

// MARK: - Session waiting

/// A step whose session waits for the user (a permission, a question): what to do, and Open session.
@MainActor final class SessionWaitingView: NSView {
    var onOpenSession: ((UUID) -> Void)?
    let key: String
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let messageLabel = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.text)
    private var sessionID: UUID?

    init(key: String, title: String) {
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        messageLabel.stringValue = "▲ \(title) is waiting for you in its session. Answer it there and the run carries on."
        let open = FlatButton(title: "Open session", style: .primary, size: .small, target: self, action: #selector(openTapped))
        let island = ReviewIsland([messageLabel, detailBar([], [open])], spacing: 8)
        let column = NSStackView(views: [detailBar([captionLabel], []), island])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            island.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(sessionID: UUID?) { self.sessionID = sessionID }

    var message: String { messageLabel.stringValue }
    func tapOpenSession() { openTapped() }

    @objc private func openTapped() { if let sessionID { onOpenSession?(sessionID) } }
}

// MARK: - Other nodes

/// Until their own detail views exist: a container's or gate's state and error.
@MainActor final class NodeStateView: NSView {
    let key: String
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.text)

    init(key: String, title: String) {
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        let column = NSStackView(views: [detailBar([captionLabel], []), stateLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            stateLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            stateLabel.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(execution: NodeExecution?) {
        let state = execution?.state ?? .pending
        stateLabel.stringValue = ["\(WorkflowStyle.glyph(for: state)) \(state.rawValue)", execution?.error]
            .compactMap { $0 }.joined(separator: " · ")
        stateLabel.textColor = WorkflowStyle.color(for: state)
    }
}
