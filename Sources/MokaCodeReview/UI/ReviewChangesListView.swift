import AppKit
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview

/// The Changes tab: the request's files on the left (what happened to them, +/−, a dot per finding), and the selected
/// file's diff on the right, with that file's findings and comments under it. Previous and next step through every
/// change, finding and comment of the request, across files, and the reviewer can comment on a line right here.
/// Opening files in the editor is for hosts that set `onOpenFile` (a recipe step's files); a review never does.
@MainActor public final class ReviewChangesListView: NSView {
    public var onOpenFile: ((_ relativePath: String, _ line: Int) -> Void)? {
        didSet {
            diffView.onOpenInEditor = onOpenFile == nil ? nil : { [weak self] line in
                guard let self, let i = self.selectedIndex else { return }
                self.onOpenFile?(self.files[i].path, line)
            }
        }
    }
    /// Posts a comment on a head-side line (one-based). Throwing keeps the composer open with the draft.
    var onPostComment: ((_ file: String, _ line: Int, _ body: String) async throws -> Void)? { didSet { updateCommentButton() } }
    var showsEditorAction: Bool { onOpenFile != nil }
    var onStatus: ((String, FindingStatus, String?) -> Void)?
    var onEditFinding: ((ReviewFinding) -> Void)?
    /// Loads both versions of a file (merge base, head) for the diff. Nil when they cannot be read.
    public var loadContents: ((ReviewDiffFile) async -> (old: String, new: String)?)?

    private let list = ChangedFileList()
    private let note = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    /// The pouring pot above "Loading…" while a file's two versions are read.
    private let loadingArt = MokaLoadingView()
    var loadingArtAnimating: Bool { loadingArt.isAnimating }
    var diffHiddenForTesting: Bool { diffView.messageForTesting != nil }
    var messageForTesting: String? { diffView.messageForTesting }
    /// The new side of the diff on screen.
    var shownTextForTesting: String { diffView.newTextForTesting }
    var fileTextForTesting: [String] { list.textForTesting }
    var diffForTesting: FileDiffView { diffView }
    /// The load the pot is waiting on. A quick local read finishes before `loadingArtDelay` and never shows it.
    private var pendingLoad: Int?
    static let loadingArtDelay: Duration = .milliseconds(200)
    private lazy var diffView = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "", language: .plain,
                                             settings: FileDiffView.editorSettings ?? AppSettings(),
                                             trailingItems: [itemPrevBtn, itemNextBtn, commentBtn])
    /// The diff above, the file's findings and comments below; the user sets how much each one gets.
    private(set) var notesSplit: PaneSplitView!
    private let findingsPane = ThemedView()
    private let findingsBox = NSStackView()
    private let findingsScroll = NSScrollView()
    private lazy var itemPrevBtn = FolioIconButton(symbol: "chevron.up.circle", tip: "Previous Finding or Comment", target: self, action: #selector(previousItem))
    private lazy var itemNextBtn = FolioIconButton(symbol: "chevron.down.circle", tip: "Next Finding or Comment", target: self, action: #selector(nextItem))
    private lazy var commentBtn = FolioIconButton(symbol: "plus.bubble", tip: "", target: self, action: #selector(addComment))
    private let composerHost = NSStackView()
    private var composer: ReviewComposerView?
    private var composerTarget: (file: String, line: Int)?
    private var composerBusy = false
    private var composerGeneration = 0
    private var commentLine: Int?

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
    private(set) var selectedIndex: Int?
    /// The changes the reviewer ticked off. A file that changes again is another change, so its tick is gone.
    private var viewed: Set<ReviewDiffFile> = []
    private var loadToken = 0
    private var expanded: Set<String> = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    public required init?(coder: NSCoder) { fatalError() }

    private func build() {
        list.checkTip = "Viewed"
        list.onSelect = { [weak self] in self?.selectByUser($0) }
        list.onOpen = { [weak self] in self?.openFile($0) }
        list.onCheck = { [weak self] index, on in self?.setViewed(index, on) }
        list.menuItems = { [weak self] index in self?.menuItems(index) ?? [] }
        note.isHidden = true
        let left = ThemedView()
        left.fill = { $0.panel }
        for v in [list, note] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; left.addSubview(v) }

        diffView.onHeadLineSelected = { [weak self] line in self?.commentLine = line; self?.updateCommentButton() }
        diffView.onNavigatePastEnd = { [weak self] in self?.stepFile(forward: $0) }
        composerHost.orientation = .vertical
        composerHost.alignment = .leading
        let diffPane = NSView()
        for v in [diffView, composerHost, loadingArt] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; diffPane.addSubview(v) }

        findingsBox.orientation = .vertical
        findingsBox.alignment = .leading
        findingsBox.spacing = 2
        findingsBox.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        findingsBox.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(findingsBox)
        findingsScroll.documentView = doc
        findingsScroll.hasVerticalScroller = true
        findingsScroll.autohidesScrollers = true
        findingsScroll.drawsBackground = false
        findingsScroll.borderType = .noBorder
        findingsScroll.translatesAutoresizingMaskIntoConstraints = false
        findingsPane.fill = { $0.panel }
        findingsPane.isHidden = true
        findingsPane.addSubview(findingsScroll)

        notesSplit = ReviewPanes.notes(diffPane, findingsPane)
        let split = ReviewPanes.files(left, notesSplit)
        split.translatesAutoresizingMaskIntoConstraints = false
        addSubview(split)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: left.topAnchor), list.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: left.leadingAnchor), list.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            note.topAnchor.constraint(equalTo: left.topAnchor, constant: 12),
            note.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 12),
            note.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -12),
            diffView.topAnchor.constraint(equalTo: diffPane.topAnchor), diffView.leadingAnchor.constraint(equalTo: diffPane.leadingAnchor),
            diffView.trailingAnchor.constraint(equalTo: diffPane.trailingAnchor), diffView.bottomAnchor.constraint(equalTo: composerHost.topAnchor),
            composerHost.leadingAnchor.constraint(equalTo: diffPane.leadingAnchor), composerHost.trailingAnchor.constraint(equalTo: diffPane.trailingAnchor),
            composerHost.bottomAnchor.constraint(equalTo: diffPane.bottomAnchor),
            loadingArt.widthAnchor.constraint(equalToConstant: 64), loadingArt.heightAnchor.constraint(equalToConstant: 64),
            loadingArt.centerXAnchor.constraint(equalTo: diffView.centerXAnchor),
            loadingArt.bottomAnchor.constraint(equalTo: diffView.centerYAnchor),
            findingsScroll.topAnchor.constraint(equalTo: findingsPane.topAnchor), findingsScroll.bottomAnchor.constraint(equalTo: findingsPane.bottomAnchor),
            findingsScroll.leadingAnchor.constraint(equalTo: findingsPane.leadingAnchor),
            findingsScroll.trailingAnchor.constraint(equalTo: findingsPane.trailingAnchor),
            findingsBox.topAnchor.constraint(equalTo: doc.topAnchor), findingsBox.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            findingsBox.trailingAnchor.constraint(equalTo: doc.trailingAnchor), findingsBox.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.topAnchor.constraint(equalTo: findingsScroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: findingsScroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: findingsScroll.contentView.widthAnchor),
            split.topAnchor.constraint(equalTo: topAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateCommentButton()
        showFile(nil)
    }

    private func updateCommentButton() {
        let ok = onPostComment != nil && commentLine != nil && loadedPath != nil
        commentBtn.isEnabled = ok
        commentBtn.toolTip = ok ? "Comment on Line \(commentLine ?? 0)"
            : "Select a line on the new side of the diff to comment on it"
        commentBtn.isHidden = onPostComment == nil
    }

    // MARK: State

    public func update(diff: ReviewDiff?, findings: [ReviewFinding], comments: [ReviewComment] = [], message: String?) {
        let previous = selectedIndex.flatMap { $0 < files.count ? files[$0].path : nil }
        let sameChange = selectedIndex.flatMap { $0 < files.count ? files[$0] : nil }.map { old in
            diff?.files.contains { $0.path == old.path && $0.section == old.section } ?? false
        } ?? false
        files = diff?.files ?? []
        self.findings = findings
        self.comments = comments
        items = Self.navItems(files: files, findings: findings, comments: comments)
        if let id = focusedItemID, !items.contains(where: { $0.id == id }) { focusedItemID = nil }
        viewed.formIntersection(files)
        showFiles()
        note.stringValue = message ?? ""
        note.isHidden = (message ?? "").isEmpty || !files.isEmpty
        list.isHidden = files.isEmpty
        if let previous, let i = files.firstIndex(where: { $0.path == previous }) {
            selectedIndex = i
            list.select(i)
            // The file's diff did not change: only its findings may have, and the reader keeps their place.
            if sameChange { showFindings() } else { select(i) }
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
    var fileRowCount: Int { list.files.count }
    var shownFindingCount: Int { findingsBox.arrangedSubviews.compactMap { $0 as? FindingBlockView }.count }
    var shownItemCount: Int { shownFindingCount + findingsBox.arrangedSubviews.filter { $0 is ReviewCommentBlockView }.count }
    var navigationOrderForTesting: [String] { items.map(\.id) }

    private func showFiles() {
        list.show([ChangedFileGroup(files: files.map { file in
            ChangedFileItem(path: file.path, oldPath: file.isRenamed ? file.oldPath : nil, change: file.change, stats: file.stats,
                            dots: findings.filter { $0.file == file.path && $0.status != .rejected }.map { RV.severity($0.severity) },
                            isChecked: viewed.contains(file))
        })])
    }

    private func setViewed(_ index: Int, _ on: Bool) {
        guard files.indices.contains(index) else { return }
        if on { viewed.insert(files[index]) } else { viewed.remove(files[index]) }
        showFiles()
    }
    func setViewedForTesting(_ index: Int, _ on: Bool) { setViewed(index, on) }
    var viewedForTesting: [String] { viewed.map(\.path).sorted() }

    private func menuItems(_ index: Int) -> [NSMenuItem] {
        guard files.indices.contains(index) else { return [] }
        let file = files[index]
        var items = [NSMenuItem(title: "Copy Path", action: #selector(copyPath(_:)), keyEquivalent: "")]
        if onOpenFile != nil, !file.isDeleted {
            items.insert(NSMenuItem(title: "Open in Editor", action: #selector(openClicked(_:)), keyEquivalent: ""), at: 0)
        }
        for item in items { item.target = self; item.tag = index }
        return items
    }
    @objc private func openClicked(_ sender: NSMenuItem) { openFile(sender.tag) }
    @objc private func copyPath(_ sender: NSMenuItem) {
        guard files.indices.contains(sender.tag) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(files[sender.tag].path, forType: .string)
    }

    /// Shows the file at `index` in the diff, at its first finding or change, or at its last change.
    func select(_ index: Int?, atLastChange: Bool? = nil) {
        guard let index, index < files.count else { return }
        selectedIndex = index
        list.select(index)
        showFile(files[index], atLastChange: atLastChange)
    }

    /// The next or previous file, at its first or last change: F7 runs through the whole request.
    private func stepFile(forward: Bool) {
        let next = selectedIndex.map { $0 + (forward ? 1 : -1) } ?? 0
        guard files.indices.contains(next) else { NSSound.beep(); return }
        focusedItemID = nil
        requestedFocusID = nil
        select(next, atLastChange: !forward)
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
        composerHost.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 8, right: 8)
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
        composerHost.edgeInsets = NSEdgeInsets()   // the diff takes its room
    }

    /// Opens the file at `index` in the editor: where the reader is when its diff is on show, else at its first change.
    func openFile(_ index: Int?) {
        guard let index, index < files.count, onOpenFile != nil, !files[index].isDeleted else { return }
        let shown = index == selectedIndex && loadedPath == files[index].path ? diffView.lineForEditor : nil
        onOpenFile?(files[index].path, shown ?? ReviewPositions.firstChange(in: files[index]))
    }

    // MARK: Showing a file

    /// `atLastChange`: the reader stepped here from change to change, so not to the first finding.
    private func showFile(_ file: ReviewDiffFile?, atLastChange: Bool? = nil) {
        loadToken += 1
        let token = loadToken
        // Another version of the file on show (the request moved on): the reader keeps their place.
        let sameFile = file != nil && loadedPath == file?.path
        itemPrevBtn.isEnabled = !items.isEmpty
        itemNextBtn.isEnabled = !items.isEmpty
        loadedPath = nil
        commentLine = nil
        updateCommentButton()
        pendingLoad = nil
        loadingArt.stopAnimation(nil)
        showFindings()
        guard let file else {
            diffView.showMessage(files.isEmpty ? "" : "Select a file to see its changes.")
            return
        }
        func say(_ text: String) { diffView.showMessage(text, title: file.path, stats: file.stats, canOpen: !file.isDeleted) }
        if file.isBinary { return say(UncomparedFile.binary.message) }
        pendingLoad = token
        Task { [weak self] in
            try? await Task.sleep(for: Self.loadingArtDelay)
            guard let self, self.pendingLoad == token, token == self.loadToken else { return }
            self.diffView.showMessage("Loading…", title: file.path, stats: file.stats)
            self.loadingArt.startAnimation(nil)
        }
        Task { [weak self] in
            guard let self else { return }
            let contents = await self.loadContents?(file)
            guard token == self.loadToken else { return }
            self.pendingLoad = nil
            self.loadingArt.stopAnimation(nil)
            guard let contents else {
                self.diffView.showMessage(UncomparedFile.unreadable.message, title: file.path, stats: file.stats, canOpen: !file.isDeleted)
                return
            }
            let name = (file.path as NSString).lastPathComponent, oldName = (file.oldPath as NSString).lastPathComponent
            self.diffView.show(title: file.path, leftTitle: file.isNew ? "Base · new file" : "Base · \(file.isRenamed ? oldName : name)", left: contents.old,
                               rightTitle: file.isDeleted ? "Head · deleted" : "Head · \(name)", right: contents.new,
                               language: Language.detect(path: file.path), stats: file.stats, atLastChange: atLastChange == true,
                               keepingPosition: sameFile)
            guard self.diffView.messageForTesting == nil else { return }   // no text to compare
            self.loadedPath = file.path
            self.updateCommentButton()
            // Start at the item being navigated to, else at the first open finding of the file, else at the first change.
            if let id = self.focusedItemID, self.items.contains(where: { $0.id == id && $0.file == file.path }) {
                self.revealFocusedLine()
            } else if !sameFile, atLastChange == nil,
                      let line = self.findings.first(where: { $0.file == file.path && $0.anchored && $0.status != .rejected })?.line {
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
        let shown = selectedIndex.flatMap { $0 < files.count ? files[$0] : nil }
        let here = items.filter { $0.file == shown?.path }
        findingsPane.isHidden = here.isEmpty
        notesSplit.panesChanged()
        guard let file = shown, !here.isEmpty else { return }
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
                let lines = open ? CodeSnippetView.lines(in: file, for: finding) : []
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
        if let focusedCard {
            DispatchQueue.main.async { focusedCard.scrollToVisible(focusedCard.bounds) }
        }
    }

    // MARK: Actions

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

private extension ReviewDiffFile {
    var change: ChangedFileItem.Change { isNew ? .added : isDeleted ? .deleted : isRenamed ? .renamed : .modified }
    var stats: ChangedFileItem.Stats? { isBinary ? nil : .init(added: additions, removed: deletions) }
}
