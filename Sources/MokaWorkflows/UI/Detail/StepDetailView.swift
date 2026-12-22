import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore

// MARK: - Step

/// A step execution: Output (rendered Markdown), Prompt (as sent, monospaced), Transcript (the live session view) and
/// Files (the run's changed files against its base commit, in the review diff viewer), and "Open in Agents ↗".
@MainActor final class StepDetailView: NSView, NSTextViewDelegate {
    enum Tab: Int { case output, prompt, transcript, files }
    private static let titles = ["Output", "Prompt", "Transcript", "Files"]
    /// Shown when the user talked to the step's session after the step ended.
    static let continuedText = "Continued by you in its session after the step ended. The output is the run's, "
        + "not the session's latest reply."

    var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    var makeSessionView: ((UUID) -> NSView?)?

    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let git: WorkflowGit
    private let tabBar = PillTabBar(titles: StepDetailView.titles, symbols: ["doc.text", "text.alignleft", "bubble.left.and.bubble.right", "folder"])
    private let captionLabel = detailTitle()
    private let errorLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.red)
    private let continuedLabel = WrapLabel(StepDetailView.continuedText, font: RV.sans(UI.Font.body), color: RV.secondary)
    private let openButton = WorkflowButton(title: "Open in Agents", symbol: "arrow.up.forward", style: .secondary, size: .small,
                                            target: nil, action: nil)
    /// "+ project instructions (N files)": shows the block the session got before the prompt.
    private let instructionsButton = WorkflowButton(title: "", style: .secondary, size: .small, target: nil, action: nil)
    private var instructions: InjectedInstructions?
    private var instructionsShown = false
    private let body = NSView()
    let placeholder = DetailPlaceholder(font: WF.text(13.5))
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
            instructions = runner.instructions(runID, key: key)
            instructionsShown = false
            outputText.textStorage?.setAttributedString(output.map {
                MarkdownRenderer.render($0, font: WF.text(13.5), codeFont: WF.mono(12))
            } ?? NSAttributedString())
            showPrompt()
            errorLabel.stringValue = execution?.error ?? ""
            errorLabel.isHidden = execution?.error == nil
            continuedLabel.isHidden = execution?.continuedByUser != true
            openButton.isHidden = execution?.sessionID == nil
        }
        applyTab()
    }

    func selectTab(_ i: Int) { tabBar.select(i) }

    // MARK: Test hooks

    var changesForTesting: ReviewChangesListView { changesView }
    var tabTitles: [String] { Self.titles }
    var selectedTab: Int { tabBar.selectedIndex }
    var caption: String { captionLabel.stringValue }
    var shownOutput: String { outputText.string }
    var shownPrompt: String { promptText.string }
    var promptFont: NSFont? { promptText.font }
    var continuedNote: String? { continuedLabel.isHidden ? nil : continuedLabel.stringValue }
    func tapOpenInAgents() { openTapped() }
    var promptInstructionsLine: String? {
        instructionsButton.isHidden ? nil : Self.instructionsLine(instructions?.files.count ?? 0, open: false)
    }
    func toggleInstructions() { instructionsTapped() }

    // MARK: Project instructions

    static func instructionsLine(_ files: Int, open: Bool) -> String {
        "\(open ? "−" : "+") project instructions (\(files) \(files == 1 ? "file" : "files"))"
    }

    private func showPrompt() {
        let block = instructionsShown ? instructions.map { $0.text + "\n\n" } ?? "" : ""
        promptText.string = block + (prompt ?? "")
        instructionsButton.title = Self.instructionsLine(instructions?.files.count ?? 0, open: instructionsShown)
    }

    @objc private func instructionsTapped() {
        instructionsShown.toggle()
        showPrompt()
    }

    // MARK: Tabs

    private func applyTab() {
        let tab = Tab(rawValue: tabBar.selectedIndex) ?? .output
        outputScroll.isHidden = tab != .output || output == nil
        promptScroll.isHidden = tab != .prompt || prompt == nil
        instructionsButton.isHidden = tab != .prompt || prompt == nil || instructions == nil
        // The changes list needs a wide pane: it joins the view only while its tab shows, so the other tabs leave the
        // timeline beside them its width.
        if tab == .files, changesView.superview == nil {
            changesView.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(changesView, positioned: .below, relativeTo: placeholder)
            NSLayoutConstraint.activate([
                changesView.topAnchor.constraint(equalTo: body.topAnchor), changesView.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                changesView.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                changesView.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            ])
        } else if tab != .files, changesView.superview != nil {
            changesView.removeFromSuperview()
        }
        changesView.isHidden = tab != .files
        if tab == .transcript { showSession() }
        shownSessionView?.isHidden = tab != .transcript
        if tab == .files { refreshFiles() }

        let message: String?
        var working = false
        switch tab {
        case .output where output == nil:
            working = execution?.state == .running || execution?.state == .needsUser
            message = working ? "The step is working on it…"
                : execution?.hasOutput == false && execution?.state == .done ? "This step's output is not captured."
                : "No output yet."
        case .prompt where prompt == nil: message = "The step has not started yet."
        case .transcript where shownSessionView == nil:
            message = execution?.sessionID == nil ? "The step has no session yet." : "Open the session in Agents to see its transcript."
        default: message = nil
        }
        placeholder.stringValue = message ?? ""
        placeholder.isHidden = message == nil
        placeholder.working = working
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
        changesView.loadContents = { file in
            let versions = await git.fileVersions(base: base, worktree: worktree, path: file.path)
            guard file.isRenamed else { return versions }
            return await (git.fileVersions(base: base, worktree: worktree, path: file.oldPath).old, versions.new)
        }
        changesView.onOpenFile = { [weak self] path, line in
            self?.onOpenFile?((worktree as NSString).appendingPathComponent(path), max(1, line))
        }
        Task { [weak self] in
            let files = await git.changedFiles(base: base, worktree: worktree)
            guard let self, token == self.loadToken else { return }
            self.changedFiles = files.map(\.path)
            let diff = ReviewDiff(files: files.map {
                ReviewDiffFile(oldPath: $0.oldPath ?? $0.path, newPath: $0.path, hunks: [], additions: $0.additions, deletions: $0.deletions,
                               isNew: $0.status == "A", isDeleted: $0.status == "D", isRenamed: $0.oldPath != nil, isBinary: $0.isBinary,
                               section: Self.stamp(of: (worktree as NSString).appendingPathComponent($0.path)))
            })
            self.changesView.update(diff: diff, findings: [], message: files.isEmpty ? "No files changed yet." : nil)
            self.tabBar.setTitle(files.isEmpty ? "Files" : "Files · \(files.count)", at: Tab.files.rawValue)
        }
    }

    /// Tells one version of a file on disk from the next, so the diff on show follows what the agent writes.
    private static func stamp(of path: String) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        return "\(a?[.size] ?? 0) \((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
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

    static func textView() -> NSTextView {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 18, height: 14)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        return text
    }

    static func scroll(_ text: NSTextView) -> NSScrollView {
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
        continuedLabel.isHidden = true
        tabBar.onSelect = { [weak self] _ in self?.applyTab() }
        instructionsButton.target = self
        instructionsButton.action = #selector(instructionsTapped)
        instructionsButton.isHidden = true
        let bar = detailBar([captionLabel], [instructionsButton, openButton])
        let tabs = NSStackView(views: [tabBar])
        tabs.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 8, right: 14)
        let rule = ThemedView()
        rule.fill = WF.rimFill
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let column = NSStackView(views: [bar, tabs, rule, continuedLabel, errorLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        for v in [bar, rule] as [NSView] { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        tabBar.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor, constant: -28).isActive = true
        for v in [continuedLabel, errorLabel] { v.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -36).isActive = true }
        column.setCustomSpacing(8, after: rule)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: column.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for v in [outputScroll, promptScroll] as [NSView] { pin(v, to: body) }
        body.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 18),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
}

// MARK: - Session waiting

/// A step whose session waits for the user (a permission, a question): what to do, and Open session.
@MainActor final class SessionWaitingView: NSView {
    var onOpenSession: ((UUID) -> Void)?
    let key: String
    private let captionLabel = detailTitle()
    private let messageLabel = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.text)
    private var sessionID: UUID?

    init(key: String, title: String) {
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        messageLabel.stringValue = "▲ \(title) is waiting for you in its session. Answer it there and the run carries on."
        let open = WorkflowButton(title: "Open Session", symbol: "arrow.up.forward", style: .primary, size: .small,
                                  target: self, action: #selector(openTapped))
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
