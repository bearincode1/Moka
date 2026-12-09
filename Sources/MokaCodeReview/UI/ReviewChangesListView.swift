import AppKit
import MokaCore
import MokaGitUI

/// The Changes tab: the request's files on the left (status, +/−, the findings each one has), and the selected file as
/// a highlighted diff on the right, with that file's findings under it. Double-clicking a file opens it in the editor.
@MainActor public final class ReviewChangesListView: NSView {
    public var onOpenFile: ((_ relativePath: String, _ line: Int) -> Void)?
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
    private var prevBtn, nextBtn, modeBtn, openBtn: ToolbarIconButton!
    private let changeLabel = lineLabel(font: RV.mono(11), color: RV.dim)

    private var files: [ReviewDiffFile] = []
    private var findings: [ReviewFinding] = []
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
        fileTitle.lineBreakMode = .byTruncatingHead
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [fileTitle, fileStats, spacer, changeLabel, prevBtn, nextBtn, modeBtn, openBtn])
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
        for v in [headerBar, diffView, findingsPane, placeholder, loadingArt] as [NSView] { right.addSubview(v) }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor), header.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            header.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerBar.topAnchor.constraint(equalTo: right.topAnchor), headerBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: right.trailingAnchor), headerBar.heightAnchor.constraint(equalToConstant: 32),
            diffView.topAnchor.constraint(equalTo: headerBar.bottomAnchor), diffView.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            diffView.trailingAnchor.constraint(equalTo: right.trailingAnchor), diffView.bottomAnchor.constraint(equalTo: findingsPane.topAnchor),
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
    }

    // MARK: State

    public func update(diff: ReviewDiff?, findings: [ReviewFinding], message: String?) {
        let previous = selectedIndex.flatMap { $0 < files.count ? files[$0].path : nil }
        let sameFiles = files.map(\.path) == (diff?.files ?? []).map(\.path)
        files = diff?.files ?? []
        self.findings = findings
        rows.forEach { $0.removeFromSuperview() }
        rows = files.enumerated().map { i, file in
            let row = ChangedFileRow(file: file, findings: findings.filter { $0.file == file.path })
            row.onClick = { [weak self] in self?.select(i) }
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
    }

    public var fileCount: Int { files.count }
    var findingCount: Int { findings.count }
    var fileRowCount: Int { rows.count }
    var shownFindingCount: Int { findingsBox.arrangedSubviews.compactMap { $0 as? FindingBlockView }.count }

    /// Shows the file at `index` in the diff.
    func select(_ index: Int?) {
        guard let index, index < files.count else { return }
        selectedIndex = index
        for (i, r) in rows.enumerated() { r.isSelected = i == index }
        showFile(files[index])
    }

    /// Opens the file at `index` in the editor, at its first changed line.
    func openFile(_ index: Int?) {
        guard let index, index < files.count else { return }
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
                self.placeholder.stringValue = "This file's versions could not be read. Open it in the editor instead."
                return
            }
            self.placeholder.isHidden = true
            self.diffView.isHidden = false
            let name = (file.path as NSString).lastPathComponent
            self.diffView.show(title: file.path, leftTitle: file.isNew ? "(new file)" : "Base · \(name)", left: contents.old,
                               rightTitle: file.isDeleted ? "(deleted)" : "Head · \(name)", right: contents.new,
                               language: Language.detect(path: file.path))
            // Start at the first open finding of the file, else at the first change.
            if let line = self.findings.first(where: { $0.file == file.path && $0.anchored && $0.status != .rejected })?.line {
                DispatchQueue.main.async { [weak self] in
                    guard let self, token == self.loadToken else { return }
                    self.layoutSubtreeIfNeeded()
                    self.diffView.reveal(newLine: line)
                }
            }
        }
    }

    private func showFindings() {
        findingsBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let i = selectedIndex, i < files.count else { findingsHeight.constant = 0; return }
        let file = files[i]
        let here = FindingGroup.grouped(findings.filter { $0.file == file.path }).flatMap(\.1)
        guard !here.isEmpty else { findingsHeight.constant = 0; return }
        let caption = lineLabel(font: RV.sans(UI.Font.caption, .semibold))
        let c = NSMutableAttributedString()
        c.append(RV.attributed("FINDINGS IN THIS FILE", RV.sans(UI.Font.caption, .semibold), RV.secondary))
        c.append(RV.attributed("  \(here.count)", RV.mono(11, bold: true), RV.accent))
        caption.attributedStringValue = c
        findingsBox.addArrangedSubview(caption)
        for finding in here {
            let open = expanded.contains(finding.id)
            let lines = open && finding.anchored ? CodeSnippetView.lines(in: file, start: finding.startLine, line: finding.line) : []
            let card = FindingBlockView(finding: finding, snippet: lines, expanded: open, showsLocation: true,
                                        canOpen: finding.anchored)
            card.onToggle = { [weak self] now in
                guard let self else { return }
                if now { self.expanded.insert(finding.id) } else { self.expanded.remove(finding.id) }
                if now, finding.anchored { self.diffView.reveal(newLine: finding.line) }
                self.showFindings()
            }
            card.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
            card.onEdit = { [weak self] in self?.onEditFinding?(finding) }
            card.onOpen = { [weak self] in self?.onOpenFile?(finding.file, finding.line) }
            findingsBox.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: findingsBox.widthAnchor, constant: -16).isActive = true
        }
        findingsBox.layoutSubtreeIfNeeded()
        // Up to 40% of the tab; the rest scrolls.
        findingsHeight.constant = min(findingsBox.fittingSize.height + 2, max(120, bounds.height * 0.4))
    }

    // MARK: Actions

    @objc private func previousChange() { diffView.previousChange() }
    @objc private func nextChange() { diffView.nextChange() }
    @objc private func toggleMode() { diffView.toggleMode() }
    @objc private func openSelected() { openFile(selectedIndex) }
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
