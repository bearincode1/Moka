import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaReview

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
    /// Open the gate's draft pull/merge request.
    var onOpenURL: ((URL) -> Void)?
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let node: ApprovalNode
    private let tabBar: PillTabBar
    private let captionLabel = detailTitle()
    private let revisionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let openButton = WorkflowButton(title: "Open in editor", style: .secondary, size: .small, target: nil, action: nil)
    private let text = StepDetailView.textView()
    private lazy var scroll = StepDetailView.scroll(text)
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let comment = NSTextView()
    private let approveButton = WorkflowButton(title: "Approve", style: .primary, size: .small, target: nil, action: nil)
    private let changesButton = WorkflowButton(title: "Request changes", style: .secondary, size: .small, target: nil, action: nil)
    private let commentButton = WorkflowButton(title: "Comment", style: .secondary, size: .small, target: nil, action: nil)
    private let commentList = GateCommentList()
    /// "In review in draft PR #<n>" with Open PR, while the gate waits on its draft request.
    private let prLabel = lineLabel(font: RV.sans(UI.Font.body), color: RV.secondary)
    private let openPRButton = WorkflowButton(title: "Open PR", style: .secondary, size: .small, target: nil, action: nil)
    private lazy var prRow = detailBar([prLabel], [openPRButton])
    /// Passage comments not sent yet; saved on the gate (`NodeExecution.draftComments`) on every change.
    private var comments: [GateComment] = []
    private(set) var highlightedRanges: [NSRange] = []
    /// Each artifact's current file as rendered text, by source, to tell whether a quoted passage is still there.
    private var renderedCache: [String: (source: String, text: String)] = [:]
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    /// The Markdown shown, to render only when it changes.
    private var shownSource: String?

    init(runner: WorkflowRunner, runID: UUID, key: String, node: ApprovalNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.node = node
        tabBar = PillTabBar(titles: node.artifacts)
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
            stateLabel.stringValue = waitingForBranchesNote
        case .running? where execution?.pendingFeedback != nil:
            stateLabel.stringValue = "\(node.reviseStep) is revising: \(execution?.pendingFeedback ?? "")"
        case .done?: stateLabel.stringValue = "Approved."
        case .failed?: stateLabel.stringValue = execution?.error ?? "Failed."
        case nil, .pending?: stateLabel.stringValue = "The run has not reached this gate yet."
        case let state?: stateLabel.stringValue = "\(WorkflowStyle.glyph(for: state)) \(state.rawValue)"
        }
        approveButton.isEnabled = answerable
        let waiting = execution?.state == .needsUser && execution?.needs == .approval
        let inPR = waiting ? execution?.specPR.flatMap { PullRequestRef.number(fromURL: $0) } : nil
        let publishError = waiting && execution?.specPR == nil ? execution?.specPublishError : nil
        if let inPR {
            prLabel.stringValue = "In review in draft PR #\(inPR)"
            prLabel.toolTip = nil
            openPRButton.title = "Open PR"
        } else if let publishError {
            prLabel.stringValue = "Could not open the draft PR: \(publishError)"
            prLabel.toolTip = prLabel.stringValue
            openPRButton.title = "Retry"
        }
        if !retrying { openPRButton.isEnabled = true }
        prRow.isHidden = inPR == nil && publishError == nil
        let stored = execution?.draftComments ?? []
        if stored != comments { comments = stored }
        reloadRevisions()
        render()
        refreshComments()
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
    var prLineText: String? { prRow.isHidden ? nil : prLabel.stringValue }
    func tapOpenPR() { openPRTapped() }
    var prButtonTitle: String { openPRButton.title }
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
    var canComment: Bool {
        guard canAnswer, isCurrentFile, selectedArtifact != nil else { return false }
        return !selectedQuote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var commentRows: [(quote: String, text: String, changed: Bool)] {
        commentList.rows.map { ($0.quote, $0.text, $0.changed) }
    }
    var approveNeedsConfirmation: Bool { !comments.isEmpty }
    /// The height the document gets after layout.
    var documentHeight: CGFloat { scroll.frame.height }
    /// Selects the first occurrence of `s` in the shown text.
    func selectText(_ s: String) {
        text.setSelectedRange((text.string as NSString).range(of: s))
        updateCommentButton()
    }
    /// Comments the current selection with `body` (what the Comment dialog does).
    func addComment(_ body: String) {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canComment, !body.isEmpty, let name = selectedArtifact else { return }
        comments.append(GateComment(artifact: name, quote: selectedQuote, text: body))
        saveComments()
    }
    func editComment(at i: Int, text body: String) {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard comments.indices.contains(i), !body.isEmpty else { return }
        comments[i].text = body
        saveComments()
    }
    func deleteComment(at i: Int) {
        guard comments.indices.contains(i) else { return }
        comments.remove(at: i)
        saveComments()
    }
    /// The current file changed on disk (an edit after Open in editor): shows the new text.
    func reloadDocument(_ markdown: String) {
        guard let run, let name = selectedArtifact, let url = WorkflowRunner.artifactURL(run, name) else { return }
        try? markdown.write(to: url, atomically: true, encoding: .utf8)
        render()
        refreshComments()
    }
    func tapRequestChanges() { changesTapped() }
    func tapOpenInEditor() { openTapped() }

    // MARK: Content

    /// Whether the runner takes an answer now: the gate waits and no walker runs (a gate in a parallel branch waits
    /// for its siblings first).
    private var canAnswer: Bool { runner.canAnswerGate(runID, key: key) }

    private func updateChangesButton() {
        changesButton.isEnabled = canAnswer
            && (!comments.isEmpty || !comment.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: Passage comments

    /// Comments are made on the current file only, never on a stored revision.
    private var isCurrentFile: Bool { (revisionPopup.titleOfSelectedItem ?? "Current file") == "Current file" }

    private var selectedQuote: String {
        let r = text.selectedRange()
        guard r.location != NSNotFound, r.length > 0, NSMaxRange(r) <= (text.string as NSString).length else { return "" }
        return (text.string as NSString).substring(with: r)
    }

    private func updateCommentButton() { commentButton.isHidden = !canComment }

    private func saveComments() {
        runner.setDraftComments(runID, key: key, comments)
        refreshComments()
    }

    /// The artifact's current file as rendered text: the shown text when it is on screen.
    private func renderedCurrent(_ name: String) -> String {
        if name == selectedArtifact, isCurrentFile { return text.string }
        guard let run, let source = WorkflowRunner.artifactURL(run, name).flatMap({ try? String(contentsOf: $0, encoding: .utf8) })
        else { return "" }
        if let cached = renderedCache[name], cached.source == source { return cached.text }
        let rendered = MarkdownRenderer.render(source, font: RV.sans(UI.Font.base), codeFont: RV.mono(UI.Font.body)).string
        renderedCache[name] = (source, rendered)
        return rendered
    }

    /// The list, the highlights on the shown file, and the buttons, from `comments` and what is on screen.
    private func refreshComments() {
        var texts: [String: String] = [:]
        commentList.show(comments.map { c in
            let current = texts[c.artifact] ?? renderedCurrent(c.artifact)
            texts[c.artifact] = current
            return GateCommentList.Row(artifact: c.artifact, quote: c.quote, text: c.text, changed: !current.contains(c.quote))
        })
        let full = NSRange(location: 0, length: (text.string as NSString).length)
        text.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        highlightedRanges = []
        if isCurrentFile, let name = selectedArtifact {
            for c in comments where c.artifact == name {
                let r = (text.string as NSString).range(of: c.quote)
                guard r.location != NSNotFound else { continue }
                text.layoutManager?.addTemporaryAttribute(.backgroundColor, value: RV.orange.withAlphaComponent(0.25),
                                                          forCharacterRange: r)
                highlightedRanges.append(r)
            }
        }
        updateCommentButton()
        updateChangesButton()
    }

    @objc private func commentTapped() {
        guard canComment else { return }
        let quote = selectedQuote
        guard let body = Self.askComment(title: "Comment on “\(GateCommentList.displayQuote(quote))”", initial: "") else { return }
        addComment(body)
    }

    private func editTapped(_ i: Int) {
        guard comments.indices.contains(i),
              let body = Self.askComment(title: "Edit comment on “\(GateCommentList.displayQuote(comments[i].quote))”",
                                         initial: comments[i].text) else { return }
        editComment(at: i, text: body)
    }

    /// A small dialog with a text field; nil when cancelled.
    private static func askComment(title: String, initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Comment")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        field.stringValue = initial
        field.placeholderString = "What should change here?"
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if (notification.object as? NSTextView) === text { updateCommentButton() }
    }

    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard view === text else { return menu }
        let item = NSMenuItem(title: "Comment on Selection…", action: canComment ? #selector(commentTapped) : nil,
                              keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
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

    @objc private func revisionChanged() {
        render()
        refreshComments()
    }

    @objc private func openTapped() {
        guard let run, let name = selectedArtifact, let url = WorkflowRunner.artifactURL(run, name) else { return }
        onOpenFile?(url.path, 1)
    }

    @objc private func approveTapped() {
        if approveNeedsConfirmation {
            let alert = NSAlert()
            let n = comments.count
            alert.messageText = "You have \(n) \(n == 1 ? "comment" : "comments") that will not be sent"
            alert.informativeText = "Approving accepts the artifacts as they are and discards the comments."
            alert.addButton(withTitle: "Approve")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        runner.approve(runID, key: key)
    }

    /// The comments and the general text are cleared only when the runner takes the request.
    @objc private func changesTapped() {
        let feedback = StepText.gateFeedback(comments: comments, general: comment.string, order: node.artifacts)
        guard runner.requestChanges(runID, key: key, feedback: feedback) else { return }
        comment.string = ""
        comments = []
        refreshComments()
    }

    // MARK: Layout

    /// Open PR, or Retry when publishing the revision in the draft failed.
    @objc private func openPRTapped() {
        if let url = execution?.specPR.flatMap(URL.init(string:)) {
            onOpenURL?(url)
            return
        }
        guard execution?.specPublishError != nil, !retrying else { return }
        retrying = true
        openPRButton.isEnabled = false
        prLabel.stringValue = "Opening the draft PR…"
        Task { [weak self, runner, runID, key] in
            await runner.retrySpecPublish(runID, key: key)
            self?.retrying = false
            self?.openPRButton.isEnabled = true
        }
    }
    private var retrying = false

    private func build() {
        openPRButton.target = self
        openPRButton.action = #selector(openPRTapped)
        prRow.isHidden = true
        tabBar.onSelect = { [weak self] _ in
            guard let self else { return }
            self.revisionPopup.removeAllItems()
            self.reloadRevisions()
            self.render()
            self.refreshComments()
        }
        text.delegate = self
        commentButton.target = self
        commentButton.action = #selector(commentTapped)
        commentButton.isHidden = true
        commentButton.toolTip = "Comment on the selected passage"
        commentList.onEdit = { [weak self] i in self?.editTapped(i) }
        commentList.onDelete = { [weak self] i in self?.deleteComment(at: i) }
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

        let bar = detailBar([captionLabel], [commentButton, revisionPopup, openButton])
        let top = NSStackView(views: [tabBar, bar])
        top.orientation = .vertical
        top.spacing = 0
        let actions = detailBar([stateLabel], [changesButton, approveButton])
        actions.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        // The document keeps close to half the view; past that the comment list scrolls (it outranks the list's fit).
        let keepDocument = scroll.heightAnchor.constraint(greaterThanOrEqualTo: heightAnchor, multiplier: 0.45)
        keepDocument.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultHigh.rawValue + 1)
        prRow.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        let island = ReviewIsland([prRow, commentList, commentScroll, actions], insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12),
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
            commentList.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24),
            actions.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24),
            prRow.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24),
            keepDocument,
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
        let open = WorkflowButton(title: "Open in editor", style: .secondary, size: .small, target: self, action: #selector(openTapped))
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
