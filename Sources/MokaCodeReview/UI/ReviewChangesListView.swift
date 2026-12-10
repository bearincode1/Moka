import AppKit
import MokaCore
import MokaGitUI
import MokaReview

/// The Changes tab: the request's files on the left (status, +/−, the findings each one has), and the selected file as
/// a highlighted diff on the right, with that file's findings and comments under it. Previous/next buttons step through
/// every finding and comment of the request, across files, and the reviewer can comment on a line right here.
/// Opening files in the editor is for hosts that set `onOpenFile` (Workflow Files); a review never does.
@MainActor public final class ReviewChangesListView: NSView {
    public var onOpenFile: ((_ relativePath: String, _ line: Int) -> Void)? { didSet { updateEditorAction() } }
    /// Posts a comment on a head-side line (one-based). Throwing keeps the composer open with the draft.
    var onPostComment: ((_ file: String, _ line: Int, _ body: String) async throws -> Void)? { didSet { updateCommentButton() } }
    var showsEditorAction: Bool { onOpenFile != nil }
    var onStatus: ((String, FindingStatus, String?) -> Void)?
    var onEditFinding: ((ReviewFinding) -> Void)?
    /// Loads both versions of a file (merge base, head) for the diff. Nil when they cannot be read.
    public var loadContents: ((ReviewDiffFile) async -> (old: String, new: String)?)?
    public var settings = AppSettings()

    private let split = ThemedSplitView()
    private let fileStack = NSStackView()
    private let fileScroll = NSScrollView()
    private let note = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let fileTitle = lineLabel(font: RV.mono(UI.Font.body, bold: true))
    private let fileStats = lineLabel(font: RV.mono(11))
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    /// The pouring pot above "Loading…" while a file's two versions are read.
    private let loadingArt = MokaLoadingView()
    var loadingArtAnimating: Bool { loadingArt.isAnimating }
    var diffHiddenForTesting: Bool { diffView.isHidden }
    /// The load the pot is waiting on. A quick local read finishes before `loadingArtDelay` and never shows it.
    private var pendingLoad: Int?
    static let loadingArtDelay: Duration = .milliseconds(200)
    private lazy var diffView = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "",
                                             language: .plain, settings: settings, showsToolbar: false)
    private let findingsBox = NSStackView()
    private let findingsScroll = NSScrollView()
    private var findingsHeight: NSLayoutConstraint!
    private var prevBtn, nextBtn, modeBtn, openBtn, itemPrevBtn, itemNextBtn, commentBtn: ToolbarIconButton!
    private let composerHost = NSStackView()
    private var composer: ReviewComposerView?
    private var composerTarget: (file: String, line: Int)?
    private var composerBusy = false
    private var composerGeneration = 0
    private var commentLine: Int?
    private let changeLabel = lineLabel(font: RV.mono(11), color: RV.dim)

    private var files: [ReviewDiffFile] = []
    private var findings: [ReviewFinding] = []
    private var comments: [ReviewComment] = []
    /// Findings and comments of the files in the diff, in the order the reviewer steps through them.
    private var items: [NavItem] = []
    /// The finding or comment last navigated to ("finding:<id>" / "comment:<id>").
    private(set) var focusedItemID: String?
    /// Asked for before the diff arrived (a click in Overview or Discussion): resolved by the next `update`.
    private var requestedFocusID: String?
    /// The file whose diff is on screen, once loaded.
    private var loadedPath: String?
    private(set) var lastRevealedLineForTesting: Int?
    private var rows: [ChangedFileRow] = []
    private(set) var selectedIndex: Int?
    private var loadToken = 0
    private var expanded: Set<String> = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    public required init?(coder: NSCoder) { fatalError() }

    private func build() {
        // Left: the files.
        fileStack.orientation = .vertical
        fileStack.alignment = .leading
        fileStack.spacing = 1
        fileStack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        fileStack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(fileStack)
        fileScroll.documentView = doc
        fileScroll.hasVerticalScroller = true
        fileScroll.autohidesScrollers = true
        fileScroll.drawsBackground = false
        fileScroll.borderType = .noBorder
        fileScroll.translatesAutoresizingMaskIntoConstraints = false
        note.isHidden = true
        let left = NSView()
        left.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(fileScroll)
        left.addSubview(note)
        NSLayoutConstraint.activate([
            fileStack.topAnchor.constraint(equalTo: doc.topAnchor), fileStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            fileStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), fileStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.topAnchor.constraint(equalTo: fileScroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: fileScroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: fileScroll.contentView.widthAnchor),
            fileScroll.topAnchor.constraint(equalTo: left.topAnchor), fileScroll.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            fileScroll.trailingAnchor.constraint(equalTo: left.trailingAnchor), fileScroll.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            note.topAnchor.constraint(equalTo: left.topAnchor, constant: 12),
            note.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 12),
            note.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -12),
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            { let c = left.widthAnchor.constraint(equalToConstant: 280); c.priority = .init(400); return c }(),
        ])

        // Right: a header, the diff and the file's findings.
        prevBtn = ToolbarIconButton(symbol: "arrow.up", tip: "Previous Change", target: self, action: #selector(previousChange))
        nextBtn = ToolbarIconButton(symbol: "arrow.down", tip: "Next Change", target: self, action: #selector(nextChange))
        modeBtn = ToolbarIconButton(symbol: "rectangle.split.2x1", tip: "Side by Side / Unified", target: self, action: #selector(toggleMode))
        openBtn = ToolbarIconButton(symbol: "arrow.up.forward.square", tip: "Open in the Editor", target: self, action: #selector(openSelected))
        itemPrevBtn = ToolbarIconButton(symbol: "chevron.up.circle", tip: "Previous Finding or Comment", target: self, action: #selector(previousItem))
        itemNextBtn = ToolbarIconButton(symbol: "chevron.down.circle", tip: "Next Finding or Comment", target: self, action: #selector(nextItem))
        commentBtn = ToolbarIconButton(symbol: "plus.bubble", tip: "Comment on the Selected Line", target: self, action: #selector(addComment))
        fileTitle.lineBreakMode = .byTruncatingHead
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [fileTitle, fileStats, spacer, changeLabel, prevBtn, nextBtn, itemPrevBtn, itemNextBtn, commentBtn, modeBtn, openBtn])
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        header.translatesAutoresizingMaskIntoConstraints = false
        let headerBar = ThemedView()
        headerBar.fill = { $0.panel }
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(header)
        diffView.translatesAutoresizingMaskIntoConstraints = false
        diffView.onStatusChange = { [weak self] status in self?.changeLabel.stringValue = status }
        diffView.onHeadLineSelected = { [weak self] line in self?.commentLine = line; self?.updateCommentButton() }
        composerHost.orientation = .vertical
        composerHost.alignment = .leading
        composerHost.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 8, right: 8)
        composerHost.translatesAutoresizingMaskIntoConstraints = false

        findingsBox.orientation = .vertical
        findingsBox.alignment = .leading
        findingsBox.spacing = 2
        findingsBox.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        findingsBox.translatesAutoresizingMaskIntoConstraints = false
        let fdoc = FlippedView()
        fdoc.translatesAutoresizingMaskIntoConstraints = false
        fdoc.addSubview(findingsBox)
        findingsScroll.documentView = fdoc
        findingsScroll.hasVerticalScroller = true
        findingsScroll.autohidesScrollers = true
        findingsScroll.drawsBackground = false
        findingsScroll.borderType = .noBorder
        findingsScroll.translatesAutoresizingMaskIntoConstraints = false
        let findingsPane = ThemedView()
        findingsPane.fill = { $0.panel }
        findingsPane.topBorder = true
        findingsPane.translatesAutoresizingMaskIntoConstraints = false
        findingsPane.addSubview(findingsScroll)
        findingsHeight = findingsPane.heightAnchor.constraint(equalToConstant: 0)
        let findingsBottom = findingsScroll.bottomAnchor.constraint(equalTo: findingsPane.bottomAnchor)
        findingsBottom.priority = .init(999)

        placeholder.alignment = .center
        let right = NSView()
        right.translatesAutoresizingMaskIntoConstraints = false
        loadingArt.translatesAutoresizingMaskIntoConstraints = false
        for v in [headerBar, diffView, composerHost, findingsPane, placeholder, loadingArt] as [NSView] { right.addSubview(v) }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor), header.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            header.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerBar.topAnchor.constraint(equalTo: right.topAnchor), headerBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: right.trailingAnchor), headerBar.heightAnchor.constraint(equalToConstant: 32),
            diffView.topAnchor.constraint(equalTo: headerBar.bottomAnchor), diffView.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            diffView.trailingAnchor.constraint(equalTo: right.trailingAnchor), diffView.bottomAnchor.constraint(equalTo: composerHost.topAnchor),
            composerHost.leadingAnchor.constraint(equalTo: right.leadingAnchor), composerHost.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            composerHost.bottomAnchor.constraint(equalTo: findingsPane.topAnchor),
            findingsPane.leadingAnchor.constraint(equalTo: right.leadingAnchor), findingsPane.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            findingsPane.bottomAnchor.constraint(equalTo: right.bottomAnchor), findingsHeight,
            findingsScroll.topAnchor.constraint(equalTo: findingsPane.topAnchor, constant: 1),
            findingsScroll.leadingAnchor.constraint(equalTo: findingsPane.leadingAnchor),
            findingsScroll.trailingAnchor.constraint(equalTo: findingsPane.trailingAnchor),
            // Below the pane's 1 pt top border; gives way while the pane is collapsed to zero height.
            findingsBottom,
            findingsBox.topAnchor.constraint(equalTo: fdoc.topAnchor), findingsBox.leadingAnchor.constraint(equalTo: fdoc.leadingAnchor),
            findingsBox.trailingAnchor.constraint(equalTo: fdoc.trailingAnchor), findingsBox.bottomAnchor.constraint(equalTo: fdoc.bottomAnchor),
            fdoc.topAnchor.constraint(equalTo: findingsScroll.contentView.topAnchor),
            fdoc.leadingAnchor.constraint(equalTo: findingsScroll.contentView.leadingAnchor),
            fdoc.widthAnchor.constraint(equalTo: findingsScroll.contentView.widthAnchor),
            placeholder.centerYAnchor.constraint(equalTo: diffView.centerYAnchor),
            loadingArt.widthAnchor.constraint(equalToConstant: 64), loadingArt.heightAnchor.constraint(equalToConstant: 64),
            loadingArt.centerXAnchor.constraint(equalTo: placeholder.centerXAnchor),
            loadingArt.bottomAnchor.constraint(equalTo: placeholder.topAnchor, constant: -12),
            placeholder.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 24),
            placeholder.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -24),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])

        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        showFile(nil)
        updateEditorAction()
    }

    private func updateEditorAction() { openBtn?.isHidden = !showsEditorAction }

    private func updateCommentButton() {
        let ok = onPostComment != nil && commentLine != nil && loadedPath != nil
        commentBtn?.isEnabled = ok
        commentBtn?.toolTip = ok ? "Comment on line \(commentLine ?? 0)"
            : "Select a line on the new side of the diff to comment on it"
        commentBtn?.isHidden = onPostComment == nil
    }

    // MARK: State

    public func update(diff: ReviewDiff?, findings: [ReviewFinding], comments: [ReviewComment] = [], message: String?) {
        let previous = selectedIndex.flatMap { $0 < files.count ? files[$0].path : nil }
        let sameFiles = files.map(\.path) == (diff?.files ?? []).map(\.path)
        files = diff?.files ?? []
        self.findings = findings
        self.comments = comments
        items = Self.navItems(files: files, findings: findings, comments: comments)
        if let id = focusedItemID, !items.contains(where: { $0.id == id }) { focusedItemID = nil }
        rows.forEach { $0.removeFromSuperview() }
        rows = files.enumerated().map { i, file in
            let row = ChangedFileRow(file: file, findings: findings.filter { $0.file == file.path })
            row.onClick = { [weak self] in self?.selectByUser(i) }
            row.onDoubleClick = { [weak self] in self?.openFile(i) }
            fileStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: fileStack.widthAnchor, constant: -12).isActive = true
            return row
        }
        note.stringValue = message ?? ""
        note.isHidden = (message ?? "").isEmpty
        fileScroll.isHidden = !note.isHidden && files.isEmpty
        if let previous, let i = files.firstIndex(where: { $0.path == previous }) {
            selectedIndex = i
            rows[i].isSelected = true
            if sameFiles { showFindings() } else { select(i) }
        } else if !files.isEmpty {
            // Start where the attention is: the first file with a finding, else the first file.
            let first = files.firstIndex { f in findings.contains { $0.file == f.path && $0.status != .rejected } } ?? 0
            select(first)
        } else {
            selectedIndex = nil
            showFile(nil)
        }
        if let id = requestedFocusID, !files.isEmpty {
            requestedFocusID = nil
            focus(itemID: id)
        }
    }

    public var fileCount: Int { files.count }
    var findingCount: Int { findings.count }
    var fileRowCount: Int { rows.count }
    var shownFindingCount: Int { findingsBox.arrangedSubviews.compactMap { $0 as? FindingBlockView }.count }
    var shownItemCount: Int { shownFindingCount + findingsBox.arrangedSubviews.filter { $0 is ReviewCommentBlockView }.count }
    var navigationOrderForTesting: [String] { items.map(\.id) }

    /// Shows the file at `index` in the diff.
    func select(_ index: Int?) {
        guard let index, index < files.count else { return }
        selectedIndex = index
        for (i, r) in rows.enumerated() { r.isSelected = i == index }
        showFile(files[index])
    }

    /// The reviewer picked a file: whatever navigation was under way no longer applies.
    func selectByUser(_ index: Int?) {
        focusedItemID = nil
        requestedFocusID = nil
        select(index)
    }

    // MARK: Stepping through findings and comments

    struct NavItem: Equatable {
        enum Kind: Equatable { case finding(ReviewFinding), comment(ReviewComment) }
        let id: String
        let file: String
        let line: Int?
        let kind: Kind
    }

    /// By file in the diff's order, then by line (items with no line last), then findings before comments.
    static func navItems(files: [ReviewDiffFile], findings: [ReviewFinding], comments: [ReviewComment]) -> [NavItem] {
        var raw: [NavItem] = findings.map {
            NavItem(id: "finding:\($0.id)", file: $0.file, line: $0.anchored ? $0.line : nil, kind: .finding($0))
        }
        raw += comments.compactMap { c in
            c.path.map { NavItem(id: "comment:\(c.id)", file: $0, line: c.line, kind: .comment(c)) }
        }
        let order = Dictionary(files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { a, _ in a })
        return raw.enumerated().compactMap { i, item in order[item.file].map { (i, $0, item) } }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                let la = a.2.line ?? .max, lb = b.2.line ?? .max
                return la != lb ? la < lb : a.0 < b.0
            }.map(\.2)
    }

    func focusNext() { step(1) }
    func focusPrevious() { step(-1) }

    private func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = focusedItemID.flatMap { id in items.firstIndex { $0.id == id } }
        let next = current.map { ($0 + delta + items.count) % items.count } ?? (delta > 0 ? 0 : items.count - 1)
        focus(itemID: items[next].id)
    }

    /// Goes to a finding or comment: selects its file, reveals its line once the diff is there and marks its card.
    /// Asked before the diff exists, it waits for it. False when there is no such item.
    @discardableResult
    func focus(itemID: String) -> Bool {
        guard !files.isEmpty else { requestedFocusID = itemID; return false }
        guard let item = items.first(where: { $0.id == itemID }),
              let fi = files.firstIndex(where: { $0.path == item.file }) else { return false }
        requestedFocusID = nil
        focusedItemID = itemID
        if case .finding(let f) = item.kind { expanded.insert(f.id) }
        if selectedIndex != fi {
            select(fi)   // the diff's load reveals the line
        } else {
            showFindings()
            if loadedPath == item.file { revealFocusedLine() }
        }
        return true
    }

    /// Forgets where navigation was and what was asked for: the request on show is another one, or none.
    func resetNavigation() {
        focusedItemID = nil
        requestedFocusID = nil
        closeComposer()
    }

    private func revealFocusedLine() {
        guard let id = focusedItemID, let item = items.first(where: { $0.id == id }), let line = item.line else { return }
        let token = loadToken
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.loadToken, self.focusedItemID == id else { return }
            self.layoutSubtreeIfNeeded()
            self.lastRevealedLineForTesting = line
            self.diffView.reveal(newLine: line)
        }
    }

    // MARK: Commenting

    @objc private func addComment() {
        guard let i = selectedIndex, i < files.count, let line = commentLine, onPostComment != nil, loadedPath == files[i].path else { return }
        beginComposer(file: files[i].path, line: line)
    }

    func beginComposer(file: String, line: Int) {
        closeComposer()
        let view = ReviewComposerView(frame: .zero)
        view.fillsWidth()
        view.configure(start: line, end: line, submitTitle: "Post comment", location: file)
        view.onSubmit = { [weak self] body in Task { [weak self] in await self?.submitComposer(body) } }
        view.onCancel = { [weak self] in self?.closeComposer() }
        view.translatesAutoresizingMaskIntoConstraints = false
        composerTarget = (file, line)
        composer = view
        composerHost.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: composerHost.widthAnchor, constant: -16).isActive = true
    }

    var composerDraftForTesting: String? { composer?.draft }
    func setComposerDraftForTesting(_ text: String) { composer?.setDraft(text) }

    /// Sends the draft. Success closes the composer; a failure leaves it open with the draft and the reason.
    func submitComposer(_ body: String) async {
        guard let target = composerTarget, let post = onPostComment, !composerBusy, let view = composer else { return }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            view.showError(ReviewPostError.empty.localizedDescription)
            return
        }
        composerBusy = true
        view.setBusy(true)
        let generation = composerGeneration
        do {
            try await post(target.file, target.line, body)
            if generation == composerGeneration { closeComposer() }
        } catch {
            guard generation == composerGeneration else { return }
            composerBusy = false
            view.setBusy(false)
            view.showError(error.localizedDescription)
        }
    }

    private func closeComposer() {
        composerGeneration += 1
        composerBusy = false
        composerTarget = nil
        composer?.removeFromSuperview()
        composer = nil
    }

    /// Opens the file at `index` in the editor, at its first changed line.
    func openFile(_ index: Int?) {
        guard let index, index < files.count, onOpenFile != nil else { return }
        onOpenFile?(files[index].path, ReviewPositions.firstChange(in: files[index]))
    }

    /// Opens the finding at `index` (in all findings) in the editor, at its line.
    func openFinding(_ index: Int?) {
        guard let index, index < findings.count, findings[index].anchored else { return }
        onOpenFile?(findings[index].file, findings[index].line)
    }

    // MARK: Showing a file

    private func showFile(_ file: ReviewDiffFile?) {
        loadToken += 1
        let token = loadToken
        for b in [prevBtn, nextBtn, modeBtn, openBtn] { b?.isEnabled = file != nil }
        itemPrevBtn?.isEnabled = !items.isEmpty
        itemNextBtn?.isEnabled = !items.isEmpty
        loadedPath = nil
        commentLine = nil
        updateCommentButton()
        guard let file else {
            fileTitle.stringValue = ""
            fileStats.attributedStringValue = NSAttributedString()
            changeLabel.stringValue = ""
            diffView.isHidden = true
            placeholder.stringValue = files.isEmpty ? "" : "Select a file to see its changes."
            placeholder.isHidden = placeholder.stringValue.isEmpty
            pendingLoad = nil
            loadingArt.stopAnimation(nil)
            showFindings()
            return
        }
        fileTitle.stringValue = file.path
        let stats = NSMutableAttributedString()
        stats.append(RV.attributed("+\(file.additions)", RV.mono(11), RV.green))
        stats.append(RV.attributed(" −\(file.deletions)", RV.mono(11), RV.red))
        fileStats.attributedStringValue = stats
        showFindings()
        if file.isBinary {
            diffView.isHidden = true
            placeholder.stringValue = "Binary file: no text to compare."
            placeholder.isHidden = false
            pendingLoad = nil
            loadingArt.stopAnimation(nil)
            return
        }
        placeholder.stringValue = "Loading…"
        placeholder.isHidden = false
        pendingLoad = token
        Task { [weak self] in
            try? await Task.sleep(for: Self.loadingArtDelay)
            guard let self, self.pendingLoad == token, token == self.loadToken else { return }
            self.diffView.isHidden = true   // the pot must not be drawn over the previous file's diff
            self.loadingArt.startAnimation(nil)
        }
        Task { [weak self] in
            guard let self else { return }
            let contents = await self.loadContents?(file)
            guard token == self.loadToken else { return }
            self.pendingLoad = nil
            self.loadingArt.stopAnimation(nil)
            guard let contents else {
                self.diffView.isHidden = true
                self.placeholder.stringValue = "This file's versions could not be read."
                    + (self.showsEditorAction ? " Open it in the editor instead." : "")
                return
            }
            self.placeholder.isHidden = true
            self.diffView.isHidden = false
            let name = (file.path as NSString).lastPathComponent
            self.diffView.show(title: file.path, leftTitle: file.isNew ? "(new file)" : "Base · \(name)", left: contents.old,
                               rightTitle: file.isDeleted ? "(deleted)" : "Head · \(name)", right: contents.new,
                               language: Language.detect(path: file.path))
            self.loadedPath = file.path
            self.updateCommentButton()
            // Start at the item being navigated to, else at the first open finding of the file, else at the first change.
            if let id = self.focusedItemID, self.items.contains(where: { $0.id == id && $0.file == file.path }) {
                self.revealFocusedLine()
            } else if let line = self.findings.first(where: { $0.file == file.path && $0.anchored && $0.status != .rejected })?.line {
                DispatchQueue.main.async { [weak self] in
                    guard let self, token == self.loadToken else { return }
                    self.layoutSubtreeIfNeeded()
                    self.lastRevealedLineForTesting = line
                    self.diffView.reveal(newLine: line)
                }
            }
        }
    }

    private func showFindings() {
        findingsBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let i = selectedIndex, i < files.count else { findingsHeight.constant = 0; return }
        let file = files[i]
        let here = items.filter { $0.file == file.path }
        guard !here.isEmpty else { findingsHeight.constant = 0; return }
        let caption = lineLabel(font: RV.sans(UI.Font.caption, .semibold))
        let c = NSMutableAttributedString()
        c.append(RV.attributed("FINDINGS AND COMMENTS IN THIS FILE", RV.sans(UI.Font.caption, .semibold), RV.secondary))
        c.append(RV.attributed("  \(here.count)", RV.mono(11, bold: true), RV.accent))
        caption.attributedStringValue = c
        findingsBox.addArrangedSubview(caption)
        var focusedCard: NSView?
        for item in here {
            let card: NSView
            switch item.kind {
            case .finding(let finding):
                let open = expanded.contains(finding.id)
                let lines = open && finding.anchored ? CodeSnippetView.lines(in: file, start: finding.startLine, line: finding.line) : []
                let block = FindingBlockView(finding: finding, snippet: lines, expanded: open, showsLocation: true,
                                             canOpen: finding.anchored && showsEditorAction)
                block.onToggle = { [weak self] now in
                    guard let self else { return }
                    if now { self.expanded.insert(finding.id) } else { self.expanded.remove(finding.id) }
                    self.focusedItemID = item.id
                    if now, finding.anchored { self.lastRevealedLineForTesting = finding.line; self.diffView.reveal(newLine: finding.line) }
                    self.showFindings()
                }
                block.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
                block.onEdit = { [weak self] in self?.onEditFinding?(finding) }
                block.onOpen = { [weak self] in self?.onOpenFile?(finding.file, finding.line) }
                card = block
            case .comment(let comment):
                let block = ReviewCommentBlockView(comment: comment)
                block.onSelect = { [weak self] in self?.focus(itemID: item.id) }
                card = block
            }
            if item.id == focusedItemID {
                card.wantsLayer = true
                card.layer?.borderWidth = 1.5
                card.layer?.cornerRadius = 8
                card.layer?.borderColor = ChromeTheme.current(for: self).accent.cgColor
                focusedCard = card
            }
            findingsBox.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: findingsBox.widthAnchor, constant: -16).isActive = true
        }
        findingsBox.layoutSubtreeIfNeeded()
        // Up to 40% of the tab; the rest scrolls.
        findingsHeight.constant = min(findingsBox.fittingSize.height + 2, max(120, bounds.height * 0.4))
        if let focusedCard {
            DispatchQueue.main.async { focusedCard.scrollToVisible(focusedCard.bounds) }
        }
    }

    // MARK: Actions

    @objc private func previousChange() { diffView.previousChange() }
    @objc private func nextChange() { diffView.nextChange() }
    @objc private func toggleMode() { diffView.toggleMode() }
    @objc private func openSelected() { openFile(selectedIndex) }
    @objc private func previousItem() { focusPrevious() }
    @objc private func nextItem() { focusNext() }
}

/// A comment already on the request, under the diff next to the findings: author, date, where it is and its text.
@MainActor final class ReviewCommentBlockView: NSView {
    var onSelect: (() -> Void)?

    init(comment: ReviewComment) {
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        translatesAutoresizingMaskIntoConstraints = false
        let head = NSMutableAttributedString()
        head.append(RV.attributed("● ", RV.mono(10), comment.isResolved == true ? RV.green : RV.accent))
        head.append(RV.attributed(comment.author, RV.sans(UI.Font.base, .semibold), RV.text))
        if let d = comment.createdAt {
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
            head.append(RV.attributed("  \(df.string(from: d))", RV.mono(10), RV.dim))
        }
        if comment.isResolved == true { head.append(RV.attributed("  ✓ resolved", RV.mono(10), RV.green)) }
        let title = lineLabel(); title.attributedStringValue = head
        let place = (comment.path ?? "") + (comment.line.map { ":\($0)" } ?? "")
        let loc = lineLabel(); loc.lineBreakMode = .byTruncatingMiddle
        let l = NSMutableAttributedString()
        l.append(RV.attributed("└ ", RV.mono(11), RV.dim))
        l.append(RV.attributed(place, RV.mono(11), RV.secondary))
        if comment.line == nil { l.append(RV.attributed("  · not on a line", RV.label(11), RV.orange)) }
        loc.attributedStringValue = l
        let text = WrapLabel(MarkdownLite.strip(comment.body), font: RV.sans(UI.Font.base), color: RV.text)
        let stack = NSStackView(views: [title, loc, text])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            text.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Comment by \(comment.author) on \(place)")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { onSelect?() }
}

/// One file of the request: status letter, name and folder, +/− and a dot per finding in its severity colour.
@MainActor final class ChangedFileRow: NSView {
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(file: ReviewDiffFile, findings: [ReviewFinding]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let (letter, color): (String, NSColor) = file.isNew ? ("A", RV.green) : file.isDeleted ? ("D", RV.red)
            : file.isRenamed ? ("R", RV.blue) : ("M", RV.orange)
        let status = lineLabel(letter, font: RV.mono(11, bold: true), color: color)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        let name = (file.path as NSString).lastPathComponent
        let folder = (file.path as NSString).deletingLastPathComponent
        let title = lineLabel(name, font: RV.sans(UI.Font.body, .medium), color: file.isDeleted ? RV.dim : RV.text)
        title.lineBreakMode = .byTruncatingMiddle
        let folderLabel = lineLabel(folder.isEmpty ? "project root" : folder, font: RV.mono(10), color: RV.dim)
        folderLabel.lineBreakMode = .byTruncatingHead
        let names = NSStackView(views: [title, folderLabel])
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = 1
        names.setHuggingPriority(.init(1), for: .horizontal)
        names.setClippingResistancePriority(.init(200), for: .horizontal)
        toolTip = file.path

        let right = NSMutableAttributedString()
        let open = findings.filter { $0.status != .rejected }
        for f in open.prefix(5) { right.append(RV.attributed("●", RV.mono(9), RV.severity(f.severity))) }
        if open.count > 5 { right.append(RV.attributed("+\(open.count - 5)", RV.mono(9), RV.secondary)) }
        if !open.isEmpty { right.append(RV.attributed("  ", RV.mono(10), RV.dim)) }
        right.append(RV.attributed("+\(file.additions)", RV.mono(10), RV.green))
        right.append(RV.attributed(" −\(file.deletions)", RV.mono(10), RV.red))
        let stats = lineLabel()
        stats.attributedStringValue = right
        stats.setContentCompressionResistancePriority(.required, for: .horizontal)
        stats.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [status, names, stats])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 36),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityRole(.row)
        setAccessibilityLabel(file.path)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected || hovering else { return }
        let t = ChromeTheme.current(for: self)
        (isSelected ? t.selected : t.hover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { event.clickCount >= 2 ? onDoubleClick?() : onClick?() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
