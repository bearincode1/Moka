import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaReview

// MARK: - Approval

/// Renders Markdown into a read-only text view as a Folio document.
@MainActor func showMarkdown(_ source: String, in text: NSTextView) {
    text.textStorage?.setAttributedString(FolioDocument.render(source))
}

/// A Markdown artifact as a Folio II document: Inter semibold 28 for the title, Inter 16.5 semibold for sections,
/// body in Inter 15.5 at 1.56 line height, accent bullets, inline code in JetBrains Mono on a tinted chip.
@MainActor enum FolioDocument {
    static let bodySize: CGFloat = 15.5
    static let pill = NSAttributedString.Key("moka.pill")

    static func render(_ source: String) -> NSAttributedString {
        let body = UI.Font.ui(bodySize)
        let out = NSMutableAttributedString(attributedString: MarkdownRenderer.render(source, font: body, codeFont: UI.Font.monoUI(13.5)))
        let ns = out.string as NSString
        var location = 0
        while location < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(para) }
            let font = out.attribute(.font, at: para.location, effectiveRange: nil) as? NSFont
            let style = ((out.attribute(.paragraphStyle, at: para.location, effectiveRange: nil) as? NSParagraphStyle)?
                .mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            let size = font?.pointSize ?? bodySize
            let heading = size > bodySize + 0.5 && style.textBlocks.isEmpty
            if heading {
                let level1 = size >= bodySize + 5
                let f = level1 ? UI.Font.heading(28) : UI.Font.ui(16.5, .semibold)
                out.addAttributes([.font: f, .foregroundColor: RV.text], range: para)
                style.paragraphSpacingBefore = level1 ? (para.location == 0 ? 0 : 18) : 14
                style.paragraphSpacing = level1 ? 6 : 2
                style.lineHeightMultiple = 1.0
            } else if style.textBlocks.isEmpty {
                style.lineHeightMultiple = 1.18
                out.enumerateAttribute(.foregroundColor, in: para) { value, r, _ in
                    if out.attribute(pill, at: r.location, effectiveRange: nil) == nil,
                       (value as? NSColor) == nil || out.attribute(.link, at: r.location, effectiveRange: nil) == nil {
                        out.addAttribute(.foregroundColor, value: RV.text, range: r)
                    }
                }
                // A list item's marker ("•\t") in the accent.
                let text = ns.substring(with: para)
                if let first = text.first, "•◦▪".contains(first), text.dropFirst().first == "\t" {
                    out.addAttribute(.foregroundColor, value: RV.accent, range: NSRange(location: para.location, length: 1))
                }
            }
            out.addAttribute(.paragraphStyle, value: style, range: para)
        }
        out.enumerateAttribute(pill, in: NSRange(location: 0, length: out.length)) { value, r, _ in
            guard value != nil else { return }
            out.addAttributes([.foregroundColor: RV.accent,
                               .backgroundColor: UI.dynamic { $0.accent.withAlphaComponent($0.isDark ? 0.14 : 0.08) }], range: r)
        }
        return out
    }
}

/// An approval gate: one tab per artifact, rendered as Markdown, with its stored revisions (`approvals/<artifact>-r<N>.md`)
/// and Open in Editor; below, Approve and Request changes with a comment box, enabled while the gate waits.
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
    private let captionLabel = lineLabel(font: UI.Font.ui(13), color: RV.secondary)
    /// The document's file name in the bar ("change.md").
    private let fileLabel = lineLabel(font: UI.Font.monoUI(13), color: RV.text)
    private let fileIcon = NSImageView()
    private let revisionPopup = FlatPopUpButton()
    private let openButton = WFIconButton(symbol: "open", label: "Open in Editor", target: nil, action: nil)
    private let moreButton = WFIconButton(symbol: "more", label: "More", target: nil, action: nil)
    private let text = StepDetailView.textView()
    private lazy var scroll = StepDetailView.scroll(text)
    private let stateLabel = lineLabel(font: UI.Font.ui(13), color: RV.secondary)
    private let stateIcon = NSImageView()
    private let comment = FocusTextView()
    private let commentPlaceholder = lineLabel("Note for the changes…", font: UI.Font.ui(13.5), color: RV.dim)
    private lazy var commentScroll = FlatScrollView()
    /// The note field and its placeholder.
    private let commentField = NSView()
    private let approveButton = RoastButton(kind: .primary(shortcut: nil), title: "Approve", target: nil, action: nil)
    private let changesButton = RoastButton(kind: .text(quiet: true), title: "Request Changes", target: nil, action: nil)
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
            stateLabel.stringValue = node.message ?? "Approval required"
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
        stateLabel.toolTip = answerable ? "Review the artifacts, then approve them or request changes." : stateLabel.stringValue
        stateIcon.image = WF.symbol(answerable ? "cup" : execution?.state == .done ? "done" : "cup", size: 13, weight: .regular,
                                    color: execution?.state == .failed ? RV.red : RV.secondary, for: self)
        commentField.isHidden = !answerable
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
        refreshFileName()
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
    /// The current file changed on disk (an edit after Open in Editor): shows the new text.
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
        commentPlaceholder.isHidden = !comment.string.isEmpty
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
        FormPanel(title: title, message: "What should change here?", fields: [.longText(initial: initial, height: 90)], confirm: "Comment")
            .runModal()?[0]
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

    /// The bar's file name: the artifact's file, else its name; the gate's title (and pass) in the tooltip.
    private func refreshFileName() {
        guard let name = selectedArtifact else { return }
        let file = run.flatMap { WorkflowRunner.artifactURL($0, name) }?.lastPathComponent ?? name
        fileLabel.stringValue = file
        fileLabel.toolTip = captionLabel.stringValue
        fileLabel.setAccessibilityLabel("\(captionLabel.stringValue): \(file)")
        revisionPopup.isHidden = revisionPopup.numberOfItems <= 1
    }

    @objc private func moreTapped() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = NSMenuItem(title: "Open in Editor", action: #selector(openTapped), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let comment = NSMenuItem(title: "Comment on Selection…", action: #selector(commentTapped), keyEquivalent: "")
        comment.target = self
        comment.isEnabled = canComment
        menu.addItem(comment)
        if revisionPopup.numberOfItems > 1 {
            menu.addItem(.separator())
            for title in revisionPopup.itemTitles {
                let item = NSMenuItem(title: title, action: #selector(revisionPicked(_:)), keyEquivalent: "")
                item.target = self
                item.state = title == revisionPopup.titleOfSelectedItem ? .on : .off
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }

    @objc private func revisionPicked(_ sender: NSMenuItem) {
        revisionPopup.selectItem(withTitle: sender.title)
        revisionChanged()
    }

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
            alert.addButton(withTitle: "Approve").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            guard alert.runInStyle() == .alertFirstButtonReturn else { return }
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

    /// The document bar's and footer's heights, and the text's margins (Folio II).
    static let barHeight: CGFloat = 47
    static let footerHeight: CGFloat = 69
    static let margins = NSSize(width: 27, height: 25)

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
            self.refreshFileName()
        }
        tabBar.isHidden = node.artifacts.count < 2
        text.delegate = self
        text.textContainerInset = Self.margins
        text.textContainer?.lineFragmentPadding = 0
        commentButton.target = self
        commentButton.action = #selector(commentTapped)
        commentButton.isHidden = true
        commentButton.toolTip = "Comment on the selected passage"
        commentList.onEdit = { [weak self] i in self?.editTapped(i) }
        commentList.onDelete = { [weak self] i in self?.deleteComment(at: i) }
        revisionPopup.target = self
        revisionPopup.action = #selector(revisionChanged)
        revisionPopup.toolTip = "Revisions kept when the gate asked"
        openButton.target = self
        openButton.action = #selector(openTapped)
        moreButton.target = self
        moreButton.action = #selector(moreTapped)
        approveButton.target = self
        approveButton.action = #selector(approveTapped)
        approveButton.leadingImage = FolioIcons.image("check", size: 16)
        changesButton.target = self
        changesButton.action = #selector(changesTapped)
        for b in [approveButton, changesButton] {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.heightAnchor.constraint(equalToConstant: WF.actionHeight).isActive = true
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        comment.isRichText = false
        comment.font = UI.Font.ui(13.5)
        comment.textColor = RV.text
        comment.drawsBackground = false
        comment.textContainerInset = NSSize(width: 6, height: 9.5)
        comment.isVerticallyResizable = true
        comment.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        comment.autoresizingMask = [.width]
        comment.textContainer?.widthTracksTextView = true
        comment.delegate = self
        comment.onFocusChange = { [weak self] in self?.needsLayout = true }
        comment.setAccessibilityLabel("Requested changes")
        commentScroll.documentView = comment
        commentScroll.hasVerticalScroller = true
        commentScroll.autohidesScrollers = true
        commentScroll.drawsBackground = false
        commentScroll.translatesAutoresizingMaskIntoConstraints = false
        commentField.wantsLayer = true
        commentField.layer?.cornerRadius = WF.controlRadius
        commentField.layer?.borderWidth = 1
        commentScroll.toolTip = "What should change: needed to request changes when no passage is commented"
        commentField.translatesAutoresizingMaskIntoConstraints = false
        commentPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        commentPlaceholder.setAccessibilityElement(false)
        commentField.addSubview(commentScroll)
        commentField.addSubview(commentPlaceholder)
        NSLayoutConstraint.activate([
            commentField.heightAnchor.constraint(equalToConstant: WF.actionHeight),
            commentField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            commentScroll.topAnchor.constraint(equalTo: commentField.topAnchor),
            commentScroll.bottomAnchor.constraint(equalTo: commentField.bottomAnchor),
            commentScroll.leadingAnchor.constraint(equalTo: commentField.leadingAnchor),
            commentScroll.trailingAnchor.constraint(equalTo: commentField.trailingAnchor),
            commentPlaceholder.leadingAnchor.constraint(equalTo: commentField.leadingAnchor, constant: 11),
            commentPlaceholder.centerYAnchor.constraint(equalTo: commentField.centerYAnchor),
        ])

        // The bar: the file's icon and name, the gate's title when it has passes, the artifact tabs when there are
        // several; Comment, revisions, Open in Editor and More on the right.
        fileIcon.image = FolioIcons.image("doc", size: 15)
        fileIcon.contentTintColor = RV.accent
        fileIcon.translatesAutoresizingMaskIntoConstraints = false
        fileIcon.setAccessibilityElement(false)
        captionLabel.isHidden = !key.contains("[")
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        let bar = detailBar([fileIcon, fileLabel, captionLabel, tabBar], [commentButton, revisionPopup, openButton, moreButton])
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 14)
        bar.spacing = 9
        let barLine = ThemedView()
        barLine.fill = { $0.hairline }

        // The footer: the state with the cup, the note, Request changes and Approve; the PR line and the passage
        // comments above it when there are some. Only the document scrolls.
        stateIcon.translatesAutoresizingMaskIntoConstraints = false
        stateIcon.setAccessibilityElement(false)
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentCompressionResistancePriority(.init(220), for: .horizontal)
        let actions = NSStackView(views: [stateIcon, stateLabel, commentField, changesButton, approveButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 10
        actions.setCustomSpacing(8, after: stateIcon)
        actions.setCustomSpacing(16, after: stateLabel)
        actions.heightAnchor.constraint(equalToConstant: Self.footerHeight).isActive = true
        actions.edgeInsets = NSEdgeInsets(top: 0, left: 21, bottom: 0, right: 21)
        prRow.edgeInsets = NSEdgeInsets(top: 10, left: 21, bottom: 0, right: 21)
        let commentsBox = NSStackView(views: [commentList])
        commentsBox.edgeInsets = NSEdgeInsets(top: 10, left: 21, bottom: 0, right: 21)
        let footer = NSStackView(views: [prRow, commentsBox, actions])
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 0
        for v in [prRow, commentsBox, actions] { v.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true }
        let footerLine = ThemedView()
        footerLine.fill = { $0.hairline }

        for v in [bar, barLine, scroll, footerLine, footer] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        // The document keeps close to half the view; past that the comment list scrolls (it outranks the list's fit).
        let keepDocument = scroll.heightAnchor.constraint(greaterThanOrEqualTo: heightAnchor, multiplier: 0.45)
        keepDocument.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultHigh.rawValue + 1)
        NSLayoutConstraint.activate([
            fileIcon.widthAnchor.constraint(equalToConstant: 15), fileIcon.heightAnchor.constraint(equalToConstant: 15),
            stateIcon.widthAnchor.constraint(equalToConstant: 16), stateIcon.heightAnchor.constraint(equalToConstant: 16),
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            barLine.topAnchor.constraint(equalTo: bar.bottomAnchor), barLine.heightAnchor.constraint(equalToConstant: 1),
            barLine.leadingAnchor.constraint(equalTo: leadingAnchor), barLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: barLine.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerLine.topAnchor.constraint(equalTo: scroll.bottomAnchor), footerLine.heightAnchor.constraint(equalToConstant: 1),
            footerLine.leadingAnchor.constraint(equalTo: leadingAnchor), footerLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.topAnchor.constraint(equalTo: footerLine.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor), footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            keepDocument,
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let focused = window?.firstResponder === comment
        commentField.layer?.borderColor = focused ? ChromeTheme.current(for: self).accent.cgColor : WF.resolve(WF.rim, for: self).cgColor
        comment.insertionPointColor = ChromeTheme.current(for: self).text
        commentField.layer?.backgroundColor = WF.resolve(UI.dynamic { $0.inputFill }, for: self).cgColor
    }
}

/// A text view that tells when it gains or loses the keyboard, so the box around it can show it.
@MainActor private final class FocusTextView: NSTextView {
    var onFocusChange: (() -> Void)?
    // The window's first responder changes after these return, so the box is redrawn on the next turn.
    private func told() { DispatchQueue.main.async { [weak self] in self?.onFocusChange?() } }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); told(); return ok }
    override func resignFirstResponder() -> Bool { let ok = super.resignFirstResponder(); told(); return ok }
}

/// An artifact rendered as Markdown with Open in Editor, for the run's spec strip.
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
        let open = WorkflowButton(title: "Open in Editor", style: .secondary, size: .small, target: self, action: #selector(openTapped))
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
