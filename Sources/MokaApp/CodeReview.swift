import AppKit
import MokaCore
import MokaEditor
import MokaGitUI
import MokaCodeReview
import MokaTasks

/// How a review file is shown.
enum ReviewViewMode { case unified, sideBySide, editor }

// MARK: - Code Review plugin (per-project integration)

extension ProjectWindowController {
    static func codeReviewEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.codeReview) && !projectSettings.disabledPlugins.contains(.codeReview)
    }

    var codeReviewEnabled: Bool { Self.codeReviewEnabled(settings: settings, projectSettings: projectSettings) }

    /// The project settings a review reads when it starts.
    func applyReviewProjectSettings(to panel: CodeReviewPanel) {
        panel.reviewLevel = projectSettings.reviewLevel
        panel.projectInstructions = projectSettings.projectInstructions
    }

    /// Looks up the tickets a review's brief names in Jira, while Jira is on and signed in for this project.
    var reviewTicketSource: any ReviewTicketSource {
        JiraReviewTicketSource { [weak self] in self?.reviewJiraClient() }
    }

    private func reviewJiraClient() -> JiraClient? {
        guard settings.isEnabled(.jiraIntegration), !projectSettings.disabledPlugins.contains(.jiraIntegration),
              let configuration = try? JiraConfiguration(settings: settings),
              let token = try? JiraCredentialStore.load(site: settings.jiraSiteURL, account: settings.jiraAccountEmail),
              !token.isEmpty else { return nil }
        return JiraClient(configuration: configuration, token: token)
    }

    /// Settings › Review › Pickiness for this project.
    func reviewLevelSettings() -> ReviewLevelSettingsModel {
        ReviewLevelSettingsModel(projectName: project.name, root: project.rootPath,
                                 level: projectSettings.reviewLevel) { [weak self] level in
            guard let self, !self.didShutdown else { throw ReviewLevelSettingsModel.ProjectClosed() }
            guard self.projectSettings.reviewLevel != level else { return }
            var next = self.projectSettings
            next.reviewLevel = level
            try self.environment.store.saveProjectSettings(next, root: self.project.rootPath)
            self.projectSettings = next
            if let panel = self.reviewPanel { self.applyReviewProjectSettings(to: panel) }
        }
    }

    /// `<AppSupport>/Moka/projects/<project-id>-reviews/`
    var reviewStoreDirectory: URL {
        environment.store.baseURL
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
            if visibleTool(at: .left) == .review { hideDock(.left) }
            if let current, isReviewWorktree(current.path) { leaveReviewWorktree() }
            reviewPanel?.closeReviewWorkspace()
            reviewPanel = nil
            reviewReturnPath = nil
        }
        leftStripe.setHidden(.review, !codeReviewEnabled)
        updateReviewBanner()
    }

    // MARK: Reviewing in the editor

    func openReviewLinkedFile(_ path: String, line: Int) {
        guard codeReviewEnabled, FileManager.default.fileExists(atPath: path) else { return }
        dismissWorkspaceTool()
        openFile(path, line: line)
    }

    /// Opens a file of a request from the review worktree and marks the document so the gutter shows what the request
    /// changed against its merge base.
    func openReviewFile(_ rawPath: String, line: Int, baseSHA: String) {
        let path = canonicalPath(rawPath)
        guard codeReviewEnabled, FileManager.default.fileExists(atPath: path) else { return }
        let root = canonicalPath(reviewWorktreeRoot)
        if path.hasPrefix(root + "/") {
            let name = String(path.dropFirst(root.count + 1)).split(separator: "/").first.map(String.init)
            if let name, canonicalPath(root + "/" + name) != canonicalPath(current.path) {
                if !isReviewWorktree(current.path) { reviewReturnPath = current.path }
                switchToWorktree(path: root + "/" + name)
            }
        }
        dismissWorkspaceTool()
        openFile(path, line: max(0, line - 1))
        guard let doc = current.document(for: path) else { return }
        doc.reviewBaseSHA = baseSHA
        loadReviewBase(doc)
        // The findings for this file only exist once the document is open, so the cards are attached here.
        applyReviewAnnotations()
        syncReviewCompare()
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
                let card = ReviewCards.inline(finding: finding, file: panel.diffFile(for: relative), stale: panel.isStale,
                                              width: min(width, 640),
                                              onStatus: { [weak self] status in
                                                  self?.reviewPanel?.setFindingStatus(finding.id, status, comment: nil)
                                              },
                                              onEdit: { [weak self] in self?.reviewPanel?.editFinding(finding) })
                return EditorAnnotation(line: max(0, finding.line - 1), view: card)
            }
            editor.setAnnotations(cards)
        }
    }

    /// Keeps the review view in step with the active document while a review worktree is active, and shows the
    /// editor itself when the review view is off or the active file is not a review file. The view sits inside the
    /// editor area, so the tab strip stays usable.
    func syncReviewCompare() {
        // A Git diff the user opened from the Git tool wins until it is closed.
        if let gitDiffPreview {
            // It stays in the pane it opened in while the user looks at the others.
            let home = editorAreas.first { gitDiffPreview.isDescendant(of: $0.value) }?.key
            showOverlay(gitDiffPreview, inPane: home ?? current?.panes.focused)
            return
        }
        let inReview = codeReviewEnabled && isReviewWorktree(current?.path ?? "")
        guard inReview, reviewViewMode != .editor, let doc = current?.activeDocument, doc.reviewBaseSHA != nil,
              let panel = reviewPanel, panel.diffFile(for: relativePath(of: doc)) != nil else {
            showOverlay(nil, inPane: nil)
            return
        }
        let view = reviewCodeView ?? makeReviewCodeView()
        view.update(head: doc.text, base: doc.reviewBaseContent ?? "",
                    findings: panel.findings(forFile: relativePath(of: doc)),
                    language: doc.language, settings: settings,
                    mode: reviewViewMode == .sideBySide ? .sideBySide : .unified)
        showOverlay(view, inPane: current?.panes.focused)
    }

    /// Puts `view` over one editor pane and clears the others.
    private func showOverlay(_ view: NSView?, inPane pane: Int?) {
        for (p, area) in editorAreas where p != pane { area.setOverlay(nil) }
        if let pane { editorArea(forPane: pane).setOverlay(view) }
    }

    /// The active document's path relative to its worktree.
    private func relativePath(of doc: Document) -> String {
        let worktree = canonicalPath(current.path)
        return doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
    }

    private func makeReviewCodeView() -> ReviewCodeView {
        let view = ReviewCodeView(frame: .zero)
        view.onAddComment = { [weak self] start, end, body in
            guard let self, let doc = self.current.activeDocument else { return }
            self.reviewPanel?.addManualComment(file: self.relativePath(of: doc), startLine: start, endLine: end,
                                               body: body)
        }
        view.onStatus = { [weak self] id, status, comment in
            self?.reviewPanel?.setFindingStatus(id, status, comment: comment)
        }
        view.onEdit = { [weak self] finding in self?.reviewPanel?.editFinding(finding) }
        return view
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
        applyReviewAnnotations()
        syncReviewCompare()
        let reviewing = Self.shouldShowReviewBanner(activeWorktree: current?.path, enabled: codeReviewEnabled,
                                                    projectID: project.id)
        reviewBanner.isHidden = !reviewing
        reviewBannerHeight.constant = reviewing ? 40 : 0
        updateReviewBannerGap()
        guard reviewing else { return }
        reviewBanner.update(title: reviewPanel?.reviewContextTitle ?? "Reviewing a request",
                            subtitle: reviewPanel?.reviewContextSubtitle ?? "",
                            mode: reviewViewMode)
    }

    /// Islands: the banner is a surface of its own, so the editor starts one gap below it (nothing while it is hidden).
    func updateReviewBannerGap() {
        guard reviewBannerGap != nil else { return }
        reviewBannerGap.constant = reviewBanner.isHidden ? 0 : (islandLayout?.gap ?? 0)
    }
}

/// The strip above the editor while a review worktree is active.
@MainActor final class ReviewBannerView: ThemedView {
    var onBack: (() -> Void)?
    var onNavigate: ((ReviewNavigation) -> Void)?
    var onMode: ((ReviewViewMode) -> Void)?
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let mode = QuietSegmentedControl(titles: ["Unified", "Side by Side", "Editor"])

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Built like the bar above every diff: what is shown on the left, the steps and the modes on the right.
    private func build() {
        title.font = UI.Font.ui(13, .medium)
        title.textColor = UI.text
        subtitle.font = UI.Font.ui(12)
        subtitle.textColor = UI.secondaryText
        fill = { $0.editor }
        bottomBorder = true
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.init(label === title ? 210 : 200), for: .horizontal)
        }
        mode.onSelect = { [weak self] in self?.onMode?([.unified, .sideBySide, .editor][$0]) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let steps = NSStackView(views: [
            FolioIconButton(symbol: "arrow.up", tip: "Previous Change", target: self, action: #selector(previousChange)),
            FolioIconButton(symbol: "arrow.down", tip: "Next Change", target: self, action: #selector(nextChange)),
        ])
        steps.spacing = 2
        let row = NSStackView(views: [title, subtitle, spacer, steps,
                                      RoastButton.folio("Next Finding", .secondary, compact: true, target: self, action: #selector(nextFinding)), mode,
                                      RoastButton.folio("Back", .secondary, compact: true, target: self, action: #selector(back))])
        row.orientation = .horizontal
        row.spacing = UI.Space.s
        row.edgeInsets = NSEdgeInsets(top: 0, left: UI.Space.m, bottom: 0, right: UI.Space.s)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func update(title text: String, subtitle sub: String, mode shown: ReviewViewMode) {
        title.stringValue = text
        subtitle.stringValue = sub
        mode.select(shown == .unified ? 0 : shown == .sideBySide ? 1 : 2, notify: false)
    }

    @objc private func previousChange() { onNavigate?(.previousChange) }
    @objc private func nextChange() { onNavigate?(.nextChange) }
    @objc private func nextFinding() { onNavigate?(.nextFinding) }
    @objc private func back() { onBack?() }
}
