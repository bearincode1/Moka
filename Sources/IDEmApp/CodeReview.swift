import AppKit
import IDEmCore
import IDEmEditor
import IDEmGitUI
import IDEmCodeReview

// MARK: - Code Review plugin (per-project integration)

extension ProjectWindowController {
    static func codeReviewEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.codeReview) && !projectSettings.disabledPlugins.contains(.codeReview)
    }

    var codeReviewEnabled: Bool { Self.codeReviewEnabled(settings: settings, projectSettings: projectSettings) }

    /// `<AppSupport>/IDEm/projects/<project-id>-reviews/`
    var reviewStoreDirectory: URL {
        AppEnvironment.shared.store.baseURL
            .appendingPathComponent("projects/\(project.id.uuidString)-reviews", isDirectory: true)
    }

    /// Where the reviewer's worktrees for this project live.
    var reviewWorktreeRoot: String {
        ReviewEngine.defaultWorktreeRoot.appendingPathComponent(project.id.uuidString, isDirectory: true).path
    }

    static func isReviewWorktree(_ path: String, projectID: UUID) -> Bool {
        let root = canonicalPath(ReviewEngine.defaultWorktreeRoot
            .appendingPathComponent(projectID.uuidString, isDirectory: true).path)
        return canonicalPath(path).hasPrefix(root + "/")
    }

    func isReviewWorktree(_ path: String) -> Bool { Self.isReviewWorktree(path, projectID: project.id) }

    /// nil = not a review action; otherwise whether the menu item is enabled.
    func reviewMenuEnabled(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(showReviewTool(_:)): return codeReviewEnabled
        default: return nil
        }
    }

    /// Plugin toggled in Settings, and called once when the window is set up.
    func codeReviewSettingsChanged() {
        if !codeReviewEnabled {
            reviewPanel?.cancelReview()
            reviewPanel?.closeReviewWorkspace()
            if leftTool == .review, current != nil { showTool(.project) }
            reviewPanel = nil
            reviewReturnPath = nil
        }
        leftStripe.setHidden(.review, !codeReviewEnabled)
        updateReviewBanner()
    }

    // MARK: Reviewing in the editor

    /// Opens a file of a request from the review worktree and marks the document so the gutter shows what the request
    /// changed against its merge base.
    func openReviewFile(_ rawPath: String, line: Int, baseSHA: String) {
        let path = canonicalPath(rawPath)
        guard FileManager.default.fileExists(atPath: path) else { return }
        let root = canonicalPath(reviewWorktreeRoot)
        if path.hasPrefix(root + "/") {
            let name = String(path.dropFirst(root.count + 1)).split(separator: "/").first.map(String.init)
            if let name, canonicalPath(root + "/" + name) != canonicalPath(current.path) {
                if !isReviewWorktree(current.path) { reviewReturnPath = canonicalPath(current.path) }
                switchToWorktree(path: root + "/" + name)
            }
        }
        openFile(path, line: max(0, line - 1))
        guard let doc = current.document(for: path) else { return }
        doc.reviewBaseSHA = baseSHA
        loadReviewBase(doc)
        // The findings for this file only exist once the document is open, so the cards are attached here.
        applyReviewAnnotations()
    }

    /// Reads the file as it was at the request's merge base. A file that did not exist there counts as empty, so the
    /// whole file shows as added.
    private func loadReviewBase(_ doc: Document) {
        guard let sha = doc.reviewBaseSHA, !sha.isEmpty else { return }
        let root = project.rootPath
        let worktree = canonicalPath(current.path)
        let relative = doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
        Task { [weak self, weak doc] in
            guard let doc else { return }
            let spec = "\(sha):\(relative)"
            let exists = (try? await Shell.run("git", ["cat-file", "-e", spec], cwd: root))?.succeeded ?? false
            let baseExists = (try? await Shell.run("git", ["cat-file", "-e", "\(sha)^{commit}"], cwd: root))?.succeeded ?? false
            guard baseExists else { return }
            doc.reviewBaseContent = exists ? ((try? await Shell.output("git", ["show", spec], cwd: root)) ?? "") : ""
            self?.refreshLineChanges(doc)
            self?.applyReviewAnnotations()
        }
    }

    /// Shows the request's findings for the active file as cards under their lines in the editor, and clears them
    /// everywhere else.
    func applyReviewAnnotations() {
        // Called while the window is still being set up, before there is an active worktree.
        guard let current else { return }
        let doc = current.activeDocument
        let reviewing = codeReviewEnabled && isReviewWorktree(current.path) && doc?.reviewBaseSHA != nil
        guard reviewing, let doc, let panel = reviewPanel else {
            current.documents.forEach { d in d.allEditors.forEach { $0.setAnnotations([]) } }
            return
        }
        let worktree = canonicalPath(current.path)
        let relative = doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
        let findings = panel.findings(forFile: relative).filter(\.anchored)
        for editor in doc.allEditors {
            let width = max(300, editor.bounds.width - 40)
            let cards = findings.map { finding -> EditorAnnotation in
                let card = ReviewInlineCardView(finding: finding, stale: panel.isStale, width: width)
                card.onStatus = { [weak self] status in
                    self?.reviewPanel?.setFindingStatus(finding.id, status, comment: nil)
                }
                card.onEdit = { [weak self] in self?.reviewPanel?.editFinding(finding) }
                return EditorAnnotation(line: max(0, finding.line - 1), view: card)
            }
            editor.setAnnotations(cards)
        }
    }

    /// The side-by-side diff of the active review file against the request's merge base, shown in the editor area
    /// instead of a separate window. Calling it again returns to the code.
    func toggleReviewCompare() {
        if dismissReviewCompare() { return }
        guard let doc = current.activeDocument, let sha = doc.reviewBaseSHA else { return }
        let root = project.rootPath
        let worktree = canonicalPath(current.path)
        let relative = doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
        Task { [weak self] in
            guard let self else { return }
            let base = (try? await Shell.output("git", ["show", "\(sha):\(relative)"], cwd: root)) ?? ""
            let view = FileDiffView(title: doc.name, leftTitle: "base \(String(sha.prefix(8)))", left: base,
                                    rightTitle: "request head", right: doc.text, language: doc.language,
                                    settings: self.settings)
            view.translatesAutoresizingMaskIntoConstraints = false
            self.workspace.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: self.workspace.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: self.workspace.trailingAnchor),
                view.topAnchor.constraint(equalTo: self.workspace.topAnchor),
                view.bottomAnchor.constraint(equalTo: self.workspace.bottomAnchor),
            ])
            self.editorSplit.isHidden = true
            self.reviewDiffView = view
            self.updateReviewBanner()
        }
    }

    /// Removes the inline compare view. Returns true when one was showing.
    @discardableResult
    func dismissReviewCompare() -> Bool {
        guard let view = reviewDiffView else { return false }
        view.removeFromSuperview()
        reviewDiffView = nil
        editorSplit.isHidden = false
        updateReviewBanner()
        return true
    }

    /// Adds a comment of the reviewer's own on the caret line of the active review file.
    func addReviewComment() {
        guard let doc = current.activeDocument, doc.reviewBaseSHA != nil, let panel = reviewPanel else { return }
        let worktree = canonicalPath(current.path)
        let relative = doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
        let line = doc.editor.cursorPosition.line + 1
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 140))
        let text = NSTextView(frame: scroll.bounds)
        text.isRichText = false
        text.font = .systemFont(ofSize: 12)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let alert = NSAlert()
        alert.messageText = "Comment on \(relative):\(line)"
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let body = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        panel.addManualComment(file: relative, line: line, body: body)
    }

    /// Leaves the review worktree and returns to where the reviewer came from.
    func leaveReviewWorktree() {
        let target = reviewReturnPath ?? project.rootPath
        reviewReturnPath = nil
        if canonicalPath(current.path) != canonicalPath(target) { switchToWorktree(path: target) }
    }

    /// Whether the review banner belongs above the editor. The active worktree is nil while the window is still
    /// loading, and the plugin can be off.
    static func shouldShowReviewBanner(activeWorktree: String?, enabled: Bool, projectID: UUID) -> Bool {
        guard enabled, let activeWorktree, !activeWorktree.isEmpty else { return false }
        return isReviewWorktree(activeWorktree, projectID: projectID)
    }

    /// Shows the banner while a review worktree is the active one.
    func updateReviewBanner() {
        guard reviewBannerHeight != nil else { return }
        if !(codeReviewEnabled && isReviewWorktree(current?.path ?? "")) { dismissReviewCompare() }
        applyReviewAnnotations()
        let reviewing = Self.shouldShowReviewBanner(activeWorktree: current?.path, enabled: codeReviewEnabled,
                                                    projectID: project.id)
        reviewBanner.isHidden = !reviewing
        reviewBannerHeight.constant = reviewing ? 30 : 0
        guard reviewing else { return }
        reviewBanner.update(title: reviewPanel?.reviewContextTitle ?? "Reviewing a request",
                            subtitle: reviewPanel?.reviewContextSubtitle ?? "",
                            comparing: reviewDiffView != nil)
    }
}

/// One AI finding shown under its line in the editor.
@MainActor final class ReviewInlineCardView: NSView {
    var onStatus: ((FindingStatus) -> Void)?
    var onEdit: (() -> Void)?

    init(finding: ReviewFinding, stale: Bool, width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = ReviewColors.severity(finding.severity).withAlphaComponent(0.55).cgColor
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = ReviewColors.severity(finding.severity).cgColor
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: 3),
        ])

        let severity = NSTextField(labelWithString: "  \(finding.severity.displayName.uppercased())  ")
        severity.font = .systemFont(ofSize: 9, weight: .bold)
        severity.textColor = ReviewColors.severity(finding.severity)
        severity.wantsLayer = true
        severity.layer?.cornerRadius = 3
        severity.layer?.backgroundColor = ReviewColors.severity(finding.severity).withAlphaComponent(0.16).cgColor
        severity.drawsBackground = false
        let status = NSTextField(labelWithString: finding.status.displayName)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        let header = NSStackView(views: [severity, status])
        header.orientation = .horizontal
        header.spacing = 8

        let title = NSTextField(wrappingLabelWithString: finding.title)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.preferredMaxLayoutWidth = width - 24
        title.isHidden = finding.title.isEmpty
        let comment = NSTextField(wrappingLabelWithString: finding.comment)
        comment.font = .systemFont(ofSize: 12)
        comment.preferredMaxLayoutWidth = width - 24
        let next = NSTextField(wrappingLabelWithString: finding.nextAction.isEmpty ? "" : "Next step: " + finding.nextAction)
        next.font = .systemFont(ofSize: 11)
        next.textColor = .secondaryLabelColor
        next.preferredMaxLayoutWidth = width - 24
        next.isHidden = finding.nextAction.isEmpty

        let decided = finding.status == .posted
        func button(_ text: String, _ action: Selector, enabled: Bool) -> NSButton {
            let b = NSButton(title: text, target: self, action: action)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.isEnabled = !decided && enabled
            return b
        }
        let staleNote = NSTextField(wrappingLabelWithString: "Reviewed on an older revision; rerun before posting.")
        staleNote.font = .systemFont(ofSize: 10)
        staleNote.textColor = .systemOrange
        staleNote.preferredMaxLayoutWidth = width - 24
        staleNote.isHidden = !stale
        let buttons = NSStackView(views: [button("Accept", #selector(accept), enabled: finding.status != .accepted),
                                          button("Edit…", #selector(edit), enabled: true),
                                          button("Reject", #selector(reject), enabled: finding.status != .rejected)])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        let location = NSTextField(labelWithString: "\(finding.file):\(finding.line)")
        location.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        location.textColor = .tertiaryLabelColor
        let footer = NSStackView(views: [buttons, location])
        footer.orientation = .horizontal
        footer.spacing = 10

        let stack = NSStackView(views: [header, title, comment, next, staleNote, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: width),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func accept() { onStatus?(.accepted) }
    @objc private func edit() { onEdit?() }
    @objc private func reject() { onStatus?(.rejected) }
}

/// The strip above the editor while a review worktree is active.
@MainActor final class ReviewBannerView: ThemedView {
    var onBack: (() -> Void)?
    var onNavigate: ((ReviewNavigation) -> Void)?
    var onCompare: (() -> Void)?
    var onComment: (() -> Void)?
    private let compareButton = NSButton(title: "Compare with base", target: nil, action: nil)

    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        fill = { $0.hover }
        bottomBorder = true
        func button(_ text: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: text, target: self, action: action)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            return b
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        compareButton.target = self
        compareButton.action = #selector(compare)
        compareButton.bezelStyle = .rounded
        compareButton.controlSize = .small
        compareButton.font = .systemFont(ofSize: 11)
        let row = NSStackView(views: [title, subtitle, spacer,
                                      button("◀ Prev change", #selector(previousChange)),
                                      button("Next change ▶", #selector(nextChange)),
                                      button("Next finding", #selector(nextFinding)),
                                      button("Comment on this line", #selector(comment)),
                                      compareButton,
                                      button("Back", #selector(back))])
        row.orientation = .horizontal
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func update(title text: String, subtitle sub: String, comparing: Bool = false) {
        title.stringValue = text
        subtitle.stringValue = sub
        compareButton.title = comparing ? "Back to code" : "Compare with base"
    }

    @objc private func previousChange() { onNavigate?(.previousChange) }
    @objc private func nextChange() { onNavigate?(.nextChange) }
    @objc private func nextFinding() { onNavigate?(.nextFinding) }
    @objc private func compare() { onCompare?() }
    @objc private func comment() { onComment?() }
    @objc private func back() { onBack?() }
}
