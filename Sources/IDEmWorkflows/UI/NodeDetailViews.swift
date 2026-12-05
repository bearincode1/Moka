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

    static func textView() -> NSTextView {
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

// MARK: - Approval

/// Renders Markdown into a read-only text view, keeping its scroll when the source has not changed.
@MainActor private func showMarkdown(_ source: String, in text: NSTextView) {
    text.textStorage?.setAttributedString(MarkdownRenderer.render(source, font: RV.sans(UI.Font.base),
                                                                  codeFont: RV.mono(UI.Font.body)))
}

/// An approval gate: one tab per artifact, rendered as Markdown, with its stored revisions (`approvals/<artifact>-r<N>.md`)
/// and Open in editor; below, Approve and Request changes with a comment box, enabled while the gate waits.
@MainActor final class ApprovalDetailView: NSView, NSTextViewDelegate {
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let node: ApprovalNode
    private let tabBar: FlatTabBar
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let revisionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let openButton = FlatButton(title: "Open in editor", style: .secondary, size: .small, target: nil, action: nil)
    private let text = StepDetailView.textView()
    private lazy var scroll = StepDetailView.scroll(text)
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let comment = NSTextView()
    private let approveButton = FlatButton(title: "Approve", style: .primary, size: .small, target: nil, action: nil)
    private let changesButton = FlatButton(title: "Request changes", style: .secondary, size: .small, target: nil, action: nil)
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    /// The Markdown shown, to render only when it changes.
    private var shownSource: String?

    init(runner: WorkflowRunner, runID: UUID, key: String, node: ApprovalNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.node = node
        tabBar = FlatTabBar(titles: node.artifacts)
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(run: WorkflowRun, execution: NodeExecution?) {
        self.run = run
        self.execution = execution
        let answerable = canAnswer
        switch execution?.state {
        case .needsUser? where answerable:
            stateLabel.stringValue = node.message ?? "Review the artifacts, then approve them or request changes."
        case .needsUser? where execution?.needs == .approval:
            stateLabel.stringValue = "Waiting for the other branches to finish before you can answer."
        case .running? where execution?.pendingFeedback != nil:
            stateLabel.stringValue = "\(node.reviseStep) is revising: \(execution?.pendingFeedback ?? "")"
        case .done?: stateLabel.stringValue = "Approved."
        case .failed?: stateLabel.stringValue = execution?.error ?? "Failed."
        case nil, .pending?: stateLabel.stringValue = "The run has not reached this gate yet."
        case let state?: stateLabel.stringValue = "\(WorkflowStyle.glyph(for: state)) \(state.rawValue)"
        }
        approveButton.isEnabled = answerable
        updateChangesButton()
        reloadRevisions()
        render()
    }

    /// Shows the artifact's tab.
    func selectArtifact(_ name: String) {
        guard let i = node.artifacts.firstIndex(of: name) else { return }
        tabBar.select(i)
    }

    // MARK: Test hooks

    var shownText: String { text.string }
    var approveEnabled: Bool { approveButton.isEnabled }
    var requestChangesEnabled: Bool { changesButton.isEnabled }
    var commentText: String { comment.string }
    var stateText: String { stateLabel.stringValue }
    var revisionTitles: [String] { revisionPopup.itemTitles }
    var selectedArtifact: String? { node.artifacts.indices.contains(tabBar.selectedIndex) ? node.artifacts[tabBar.selectedIndex] : nil }
    func setComment(_ s: String) {
        comment.string = s
        updateChangesButton()
    }
    func selectRevision(_ title: String) {
        revisionPopup.selectItem(withTitle: title)
        render()
    }
    func tapApprove() { approveTapped() }
    func tapRequestChanges() { changesTapped() }
    func tapOpenInEditor() { openTapped() }

    // MARK: Content

    /// Whether the runner takes an answer now: the gate waits and no walker runs (a gate in a parallel branch waits
    /// for its siblings first).
    private var canAnswer: Bool { runner.canAnswerGate(runID, key: key) }

    private func updateChangesButton() {
        changesButton.isEnabled = canAnswer && !comment.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// "Current file", then the stored revisions newest first; keeps the choice while it still exists.
    private func reloadRevisions() {
        guard let name = selectedArtifact else { return }
        let count = run?.revisions[name] ?? 0
        let titles = ["Current file"] + stride(from: count, through: 1, by: -1).map { "r\($0)" }
        guard titles != revisionPopup.itemTitles else { return }
        let selected = revisionPopup.titleOfSelectedItem
        revisionPopup.removeAllItems()
        revisionPopup.addItems(withTitles: titles)
        if let selected, titles.contains(selected) { revisionPopup.selectItem(withTitle: selected) }
    }

    private func render() {
        guard let run, let name = selectedArtifact else { return }
        let source: String?
        if let title = revisionPopup.titleOfSelectedItem, title.hasPrefix("r"), let n = Int(title.dropFirst()) {
            source = runner.revision(runID, artifact: name, revision: n)
        } else {
            source = WorkflowRunner.artifactURL(run, name).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        let shown = source ?? "_\(name) is missing._"
        guard shown != shownSource else { return }
        shownSource = shown
        showMarkdown(shown, in: text)
    }

    func textDidChange(_ notification: Notification) { updateChangesButton() }

    @objc private func revisionChanged() { render() }

    @objc private func openTapped() {
        guard let run, let name = selectedArtifact, let url = WorkflowRunner.artifactURL(run, name) else { return }
        onOpenFile?(url.path, 1)
    }

    @objc private func approveTapped() { runner.approve(runID, key: key) }

    /// The comment is cleared only when the runner takes the request.
    @objc private func changesTapped() {
        guard runner.requestChanges(runID, key: key, feedback: comment.string) else { return }
        comment.string = ""
        updateChangesButton()
    }

    // MARK: Layout

    private func build() {
        tabBar.onSelect = { [weak self] _ in
            guard let self else { return }
            self.revisionPopup.removeAllItems()
            self.reloadRevisions()
            self.render()
        }
        revisionPopup.controlSize = .small
        revisionPopup.font = RV.sans(UI.Font.body)
        revisionPopup.target = self
        revisionPopup.action = #selector(revisionChanged)
        revisionPopup.toolTip = "Revisions kept when the gate asked"
        openButton.target = self
        openButton.action = #selector(openTapped)
        approveButton.target = self
        approveButton.action = #selector(approveTapped)
        changesButton.target = self
        changesButton.action = #selector(changesTapped)

        comment.isRichText = false
        comment.font = RV.sans(UI.Font.base)
        comment.textColor = RV.text
        comment.drawsBackground = false
        comment.textContainerInset = NSSize(width: 6, height: 6)
        comment.isVerticallyResizable = true
        comment.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        comment.autoresizingMask = [.width]
        comment.textContainer?.widthTracksTextView = true
        comment.delegate = self
        let commentScroll = FlatScrollView()
        commentScroll.documentView = comment
        commentScroll.hasVerticalScroller = true
        commentScroll.autohidesScrollers = true
        commentScroll.translatesAutoresizingMaskIntoConstraints = false
        commentScroll.heightAnchor.constraint(equalToConstant: 64).isActive = true
        comment.setAccessibilityLabel("Requested changes")

        let bar = detailBar([captionLabel], [revisionPopup, openButton])
        let top = NSStackView(views: [tabBar, bar])
        top.orientation = .vertical
        top.spacing = 0
        let actions = detailBar([stateLabel], [changesButton, approveButton])
        actions.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        let island = ReviewIsland([commentScroll, actions], insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12),
                                  spacing: 8)
        for v in [top, scroll, island] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor), top.leadingAnchor.constraint(equalTo: leadingAnchor),
            top.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabBar.widthAnchor.constraint(equalTo: top.widthAnchor), bar.widthAnchor.constraint(equalTo: top.widthAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            island.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            island.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            island.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            commentScroll.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24),
            actions.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24),
        ])
    }
}

// MARK: - Questions

/// A scroll view's document that lays out from the top.
@MainActor private final class TopAlignedView: NSView { override var isFlipped: Bool { true } }

/// A step waiting for answers to its clarifying questions: one field per question (the question as its label, the
/// step's guess as placeholder), Use your best guesses (sends no answers: the guesses) and Send (an empty field sends
/// its guess), enabled while the runner takes answers. The fields keep their text when an answer is not taken.
@MainActor final class QuestionsDetailView: NSView {
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let title: String
    private let questions: [WorkflowQuestion]
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let fields: [NSTextField]
    private let guessesButton = FlatButton(title: "Use your best guesses", style: .secondary, size: .small, target: nil,
                                           action: nil)
    private let sendButton = FlatButton(title: "Send", style: .primary, size: .small, target: nil, action: nil)

    init(runner: WorkflowRunner, runID: UUID, key: String, title: String, questions: [WorkflowQuestion]) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.title = title
        self.questions = questions
        fields = questions.map { q in
            let f = NSTextField()
            f.font = RV.sans(UI.Font.base)
            f.bezelStyle = .roundedBezel
            f.placeholderString = q.guess
            f.setAccessibilityLabel(q.text)
            return f
        }
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update() {
        let answerable = canAnswer
        stateLabel.stringValue = answerable
            ? "\(title) has questions. Leave a field empty to use its guess."
            : "Waiting for the other branches to finish before you can answer."
        guessesButton.isEnabled = answerable
        sendButton.isEnabled = answerable
    }

    // MARK: Test hooks

    var questionTexts: [String] { questions.map(\.text) }
    var placeholders: [String] { fields.map { $0.placeholderString ?? "" } }
    var answers: [String] { fields.map(\.stringValue) }
    var sendEnabled: Bool { sendButton.isEnabled }
    var bestGuessesEnabled: Bool { guessesButton.isEnabled }
    var stateText: String { stateLabel.stringValue }
    func setAnswer(_ i: Int, _ s: String) { fields[i].stringValue = s }
    func tapSend() { sendTapped() }
    func tapBestGuesses() { guessesTapped() }

    // MARK: Content

    /// Whether the runner takes answers now: the step waits and no walker runs (a step in a parallel branch waits for
    /// its siblings first).
    private var canAnswer: Bool { runner.canAnswerQuestions(runID, key: key) }

    @objc private func sendTapped() { runner.answerQuestions(runID, key: key, answers: fields.map(\.stringValue)) }

    @objc private func guessesTapped() {
        runner.answerQuestions(runID, key: key, answers: Array(repeating: nil, count: questions.count))
    }

    // MARK: Layout

    private func build() {
        guessesButton.target = self
        guessesButton.action = #selector(guessesTapped)
        sendButton.target = self
        sendButton.action = #selector(sendTapped)

        var rows: [NSView] = []
        for (q, field) in zip(questions, fields) {
            rows.append(WrapLabel(q.text, font: RV.sans(UI.Font.base, .semibold), color: RV.text))
            rows.append(field)
        }
        let island = ReviewIsland(rows, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12), spacing: 6)
        for v in rows { v.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24).isActive = true }
        let document = TopAlignedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(island)
        let scroll = FlatScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let bar = detailBar([captionLabel], [])
        let actions = detailBar([stateLabel], [guessesButton, sendButton])
        for v in [bar, scroll, actions] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 4),
            actions.leadingAnchor.constraint(equalTo: leadingAnchor), actions.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            island.topAnchor.constraint(equalTo: document.topAnchor),
            island.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            island.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
    }
}

/// An artifact rendered as Markdown with Open in editor, for the run's spec strip.
@MainActor final class ArtifactPreviewView: NSView {
    var onOpenFile: ((String, Int) -> Void)?
    let name: String
    private let url: URL?
    private let text = StepDetailView.textView()

    init(name: String, url: URL?) {
        self.name = name
        self.url = url
        super.init(frame: NSRect(x: 0, y: 0, width: 560, height: 420))
        let source = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "_\(name) is missing._"
        showMarkdown(source, in: text)
        let title = lineLabel(name, font: RV.sans(UI.Font.base, .semibold), color: RV.text)
        let open = FlatButton(title: "Open in editor", style: .secondary, size: .small, target: self, action: #selector(openTapped))
        open.isEnabled = url != nil
        let bar = detailBar([title], [open])
        let scroll = StepDetailView.scroll(text)
        for v in [bar, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var shownText: String { text.string }
    func tapOpenInEditor() { openTapped() }

    @objc private func openTapped() { if let url { onOpenFile?(url.path, 1) } }
}

// MARK: - Command

/// A command execution: the command line as run, its exit code (and "timed out") and its output, monospaced.
@MainActor final class CommandDetailView: NSView {
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let node: CommandNode
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let exitLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let timedOutTag = TagView("timed out", color: RV.orange)
    private let commandLabel = WrapLabel("", font: RV.mono(UI.Font.body), color: RV.text)
    private let text = StepDetailView.textView()
    private lazy var scroll = StepDetailView.scroll(text)
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private var execution: NodeExecution?
    private var shown = false

    init(runner: WorkflowRunner, runID: UUID, key: String, node: CommandNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.node = node
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(execution: NodeExecution?) {
        guard execution != self.execution || !shown else { return }
        shown = true
        self.execution = execution
        commandLabel.stringValue = runner.prompt(runID, key: key) ?? node.run
        let output = execution?.hasOutput == true ? runner.output(runID, key: key) : nil
        text.string = output ?? ""
        let finished = execution?.state == .done && execution?.exitCode != nil
        exitLabel.stringValue = finished ? "exit \(execution?.exitCode ?? 0)" : ""
        exitLabel.textColor = execution?.exitCode == 0 ? RV.green : RV.red
        timedOutTag.isHidden = !(finished && execution?.timedOut == true)
        let message: String?
        switch execution?.state {
        case .running?: message = "The command is running…"
        case .failed?: message = execution?.error ?? "The command could not run."
        case .done? where output?.isEmpty != false: message = "The command printed nothing."
        case .done?: message = nil
        case nil, .pending?: message = "The command has not run yet."
        case let state?: message = "\(WorkflowStyle.glyph(for: state)) \(state.rawValue)"
        }
        placeholder.stringValue = message ?? ""
        placeholder.isHidden = message == nil
        scroll.isHidden = message != nil
    }

    // MARK: Test hooks

    var commandText: String { commandLabel.stringValue }
    var exitText: String { exitLabel.stringValue }
    var timedOutShown: Bool { !timedOutTag.isHidden }
    var shownOutput: String { text.string }
    var outputFont: NSFont? { text.font }

    // MARK: Layout

    private func build() {
        text.font = RV.mono(UI.Font.body)
        text.textColor = RV.text
        timedOutTag.isHidden = true
        let bar = detailBar([captionLabel], [timedOutTag, exitLabel])
        let island = ReviewIsland([commandLabel], insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12), spacing: 0)
        commandLabel.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24).isActive = true
        for v in [bar, island, scroll, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            island.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 2),
            island.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: island.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.topAnchor.constraint(equalTo: island.bottomAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
    }
}

// MARK: - Review

/// A review execution: its stored review as the review brief (as the Flows review tab shows it), the verdict in the
/// caption. With nothing to review: what happened, and Ask the coder (the latest write step's session), Review Again
/// and Skip, enabled while the runner takes the choice.
@MainActor final class ReviewDetailView: NSView {
    var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let stateLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let overview = ReviewOverviewView(frame: .zero)
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private let messageLabel = WrapLabel("There are no reviewable changes yet. Ask the coder to make the change, then "
                                         + "review again, or skip.",
                                         font: RV.sans(UI.Font.base), color: RV.text)
    private let askButton = FlatButton(title: "Ask the coder", style: .secondary, size: .small, target: nil, action: nil)
    private let againButton = FlatButton(title: "Review Again", style: .secondary, size: .small, target: nil, action: nil)
    private let skipButton = FlatButton(title: "Skip", style: .primary, size: .small, target: nil, action: nil)
    private lazy var nothingIsland = ReviewIsland([messageLabel, detailBar([], [askButton, againButton, skipButton])],
                                                  spacing: 8)
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    /// Whether the review (or its placeholder) was shown once; afterwards only a changed execution reloads it.
    private var shown = false
    private var coderSession: UUID?

    init(runner: WorkflowRunner, runID: UUID, key: String, node: ReviewNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(run: WorkflowRun, execution: NodeExecution?) {
        self.run = run
        let nothing = execution?.needs == .nothingToReview
        nothingIsland.isHidden = !nothing
        coderSession = runner.latestWriteSession(runID)
        askButton.isEnabled = coderSession != nil
        let resolvable = runner.canResolveReview(runID, key: key)
        againButton.isEnabled = resolvable
        skipButton.isEnabled = resolvable
        if nothing, !resolvable, execution?.state == .needsUser {
            stateLabel.stringValue = "waiting for the other branches to finish"
            stateLabel.textColor = RV.secondary
        } else if nothing {
            stateLabel.stringValue = "no reviewable changes"
            stateLabel.textColor = RV.orange
        } else {
            switch execution?.state {
            case .running?:
                stateLabel.stringValue = "◐ reviewing…"
                stateLabel.textColor = RV.accent
            case .done? where execution?.verdict != nil:
                let (word, color) = WorkflowStyle.verdictText(execution?.verdict)
                stateLabel.stringValue = word
                stateLabel.textColor = color
            default:
                stateLabel.stringValue = ""
            }
        }
        guard execution != self.execution || !shown else { return }
        shown = true
        self.execution = execution
        showReview()
    }

    // MARK: Test hooks

    var nothingToReviewShown: Bool { !nothingIsland.isHidden }
    var messageText: String { messageLabel.stringValue }
    var askCoderEnabled: Bool { askButton.isEnabled }
    var reviewAgainEnabled: Bool { againButton.isEnabled }
    var skipEnabled: Bool { skipButton.isEnabled }
    /// Whether the stored review's brief is shown.
    var showsReview: Bool { !overview.isHidden }
    /// The titles of the buttons in the brief (the finding cards' included).
    var briefButtonTitles: [String] {
        func buttons(_ v: NSView) -> [FlatButton] { ((v as? FlatButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
        return buttons(overview).map(\.title)
    }
    func tapAskCoder() { askTapped() }
    func tapReviewAgain() { againTapped() }
    func tapSkip() { skipTapped() }

    // MARK: Content

    private func showReview() {
        let stored = execution?.state == .done ? execution?.reviewKey.flatMap(runner.storedReview) : nil
        overview.isHidden = stored == nil
        placeholder.isHidden = stored != nil
        if let stored {
            let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary,
                                                    coverage: stored.coverage, stats: stored.stats,
                                                    ciStatus: stored.ciStatus)
            overview.update(review: stored, scorecard: card, stale: false, busy: false, postable: 0)
            return
        }
        switch execution?.state {
        case .running?: placeholder.stringValue = "The review is running."
        case .done? where execution?.verdict == nil: placeholder.stringValue = "Skipped: there was nothing to review."
        case .done?: placeholder.stringValue = "The stored review is missing."
        case .failed?: placeholder.stringValue = execution?.error ?? "The review failed."
        case nil, .pending?: placeholder.stringValue = "The review runs when the run reaches it."
        default: placeholder.stringValue = ""
        }
    }

    @objc private func askTapped() { if let coderSession { onOpenSession?(coderSession) } }
    @objc private func againTapped() { runner.reviewAgain(runID, key: key) }
    @objc private func skipTapped() { runner.skip(runID, key: key) }

    // MARK: Layout

    private func build() {
        overview.showsActions = false
        overview.showsFindingActions = false // no one records the decisions on a workflow's review
        overview.onSelectFinding = { [weak self] f in
            guard let worktree = self?.run?.worktree else { return }
            self?.onOpenFile?((worktree as NSString).appendingPathComponent(f.file), max(1, f.line))
        }
        askButton.target = self
        askButton.action = #selector(askTapped)
        askButton.toolTip = "Open the coder's session to ask for the change"
        againButton.target = self
        againButton.action = #selector(againTapped)
        skipButton.target = self
        skipButton.action = #selector(skipTapped)
        nothingIsland.isHidden = true

        let column = NSStackView(views: [detailBar([captionLabel], [stateLabel]), nothingIsland])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        let body = NSView()
        for v in [column, body] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        for v in [overview, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(v)
        }
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.arrangedSubviews[0].widthAnchor.constraint(equalTo: column.widthAnchor),
            nothingIsland.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            nothingIsland.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
            body.topAnchor.constraint(equalTo: column.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
            overview.topAnchor.constraint(equalTo: body.topAnchor), overview.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            overview.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            overview.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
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
