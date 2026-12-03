import AppKit
import IDEmCore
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
        }
    }

    /// The side-by-side diff of the active review file against the request's merge base.
    func compareReviewFileWithBase() {
        guard let doc = current.activeDocument, let sha = doc.reviewBaseSHA else { return }
        let root = project.rootPath
        let worktree = canonicalPath(current.path)
        let relative = doc.path.hasPrefix(worktree + "/") ? String(doc.path.dropFirst(worktree.count + 1)) : doc.path
        Task { [weak self] in
            guard let self else { return }
            let base = (try? await Shell.output("git", ["show", "\(sha):\(relative)"], cwd: root)) ?? ""
            DiffWindow.show(title: doc.name, leftTitle: "base \(String(sha.prefix(8)))", left: base,
                            rightTitle: "request head", right: doc.text, language: doc.language, settings: settings)
        }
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
        let reviewing = Self.shouldShowReviewBanner(activeWorktree: current?.path, enabled: codeReviewEnabled,
                                                    projectID: project.id)
        reviewBanner.isHidden = !reviewing
        reviewBannerHeight.constant = reviewing ? 30 : 0
        guard reviewing else { return }
        reviewBanner.update(title: reviewPanel?.reviewContextTitle ?? "Reviewing a request", subtitle: "")
    }
}

/// The strip above the editor while a review worktree is active.
@MainActor final class ReviewBannerView: ThemedView {
    var onBack: (() -> Void)?
    var onNavigate: ((ReviewNavigation) -> Void)?
    var onCompare: (() -> Void)?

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
        func button(_ text: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: text, target: self, action: action)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            return b
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [title, subtitle, spacer,
                                      button("◀ Prev change", #selector(previousChange)),
                                      button("Next change ▶", #selector(nextChange)),
                                      button("Next finding", #selector(nextFinding)),
                                      button("Compare with base", #selector(compare)),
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

    func update(title text: String, subtitle sub: String) {
        title.stringValue = text
        subtitle.stringValue = sub
    }

    @objc private func previousChange() { onNavigate?(.previousChange) }
    @objc private func nextChange() { onNavigate?(.nextChange) }
    @objc private func nextFinding() { onNavigate?(.nextFinding) }
    @objc private func compare() { onCompare?() }
    @objc private func back() { onBack?() }
}
