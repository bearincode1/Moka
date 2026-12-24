import AppKit
import MokaSyntax
import MokaEditor
import MokaCore
import MokaGit

/// The diff viewer of the whole app: side by side (synchronised scrolling) or unified, syntax highlighted, with
/// line-number gutters, the changed words marked, change navigation and, unless the host leaves it out, the header all
/// diffs share. Long unchanged parts are folded until the reader opens them.
@MainActor public final class FileDiffView: NSView {
    public enum Mode: Int, Sendable { case sideBySide, unified }

    /// The viewer last chosen anywhere; new viewers open in it.
    public static var preferredMode: Mode {
        get { Mode(rawValue: UserDefaults.standard.integer(forKey: "Moka.diffViewerMode")) ?? .sideBySide }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "Moka.diffViewerMode") }
    }
    private static let whitespaceKey = "Moka.diffIgnoresWhitespace", wholeFileKey = "Moka.diffShowsWholeFile"

    public var mode: Mode {
        didSet {
            guard mode != oldValue else { return }
            Self.preferredMode = mode
            applyMode()
            redrawInPlace()
        }
    }
    /// Spaces, tabs and line endings are no change. Remembered for new viewers, like the mode.
    public var ignoresWhitespace = UserDefaults.standard.bool(forKey: FileDiffView.whitespaceKey) {
        didSet {
            guard ignoresWhitespace != oldValue else { return }
            UserDefaults.standard.set(ignoresWhitespace, forKey: Self.whitespaceKey)
            load(then: arrival(keeping: readingPlace()))
        }
    }
    /// Shows every unchanged line instead of folding the long parts. Remembered for new viewers, like the mode.
    public var showsWholeFile = UserDefaults.standard.bool(forKey: FileDiffView.wholeFileKey) {
        didSet {
            guard showsWholeFile != oldValue else { return }
            UserDefaults.standard.set(showsWholeFile, forKey: Self.wholeFileKey)
            opened = []
            redrawInPlace()
        }
    }
    /// The editor's font and tab width; a change redraws the diff where the reader is.
    public var settings: AppSettings {
        didSet {
            let now = (settings.fontName, settings.fontSize, settings.tabWidth), before = (oldValue.fontName, oldValue.fontSize, oldValue.tabWidth)
            if now != before { redrawInPlace() }
        }
    }

    /// "Change 2 of 5", "3 changes", "No differences": for a host that draws its own toolbar.
    public private(set) var status = "" { didSet { header?.update(); onStatusChange?(status) } }
    public var onStatusChange: ((String) -> Void)?
    /// Next past the last change (true) or previous before the first (false): a host with several files moves on.
    /// Without it navigation wraps around within the file.
    public var onNavigatePastEnd: ((Bool) -> Void)? { didSet { header?.update() } }
    /// The editor's settings as the app last gave them. Every viewer follows a change of them.
    public static var editorSettings: AppSettings? {
        didSet { if let editorSettings { viewers.allObjects.forEach { $0.settings = editorSettings } } }
    }
    private static let viewers = NSHashTable<FileDiffView>.weakObjects()

    /// Opens the file in the editor at a line (one-based) of its new version. Set by hosts whose file is on disk.
    public var onOpenInEditor: ((Int) -> Void)? { didSet { header?.update() } }
    public var changeCount: Int { model.hunks.count }
    /// The head-side line (one-based) the selection or caret is on, when one can take a comment, else nil. Fires on
    /// every change, so a host can enable its comment action only on eligible lines.
    public var onHeadLineSelected: ((Int?) -> Void)?
    /// True once the selection was last placed in the head-side pane (not the base side, not by a re-fill).
    private var headSelectionActive = false

    /// What the index has of this file, for a host that can put single changes in it: a box beside each change says
    /// whether it is there. Nil shows none.
    public var staged: String? { didSet { if staged != oldValue { readStaged() } } }
    /// The reader put changes in or took them out.
    var onInclude: ((PartialChanges) -> Void)?
    /// The changes with those in the index marked; nil without `staged`, or while the diff on show leaves changes out.
    private(set) var inclusion: PartialChanges?

    let leftView = DiffTextView(), rightView = DiffTextView()
    let leftScroll = NSScrollView(), rightScroll = NSScrollView()
    private(set) lazy var leftGutter = DiffGutterView(scroll: leftScroll)
    private(set) lazy var rightGutter = DiffGutterView(scroll: rightScroll)
    private let leftPane = ThemedView(), rightPane = ThemedView(), separator = ThemedView()
    private let leftHeader = ThemedLabel("", size: 11, weight: .medium, role: .secondary)
    private let rightHeader = ThemedLabel("", size: 11, weight: .medium, role: .secondary)
    private let body = NSView()
    private let message = ThemedLabel("", size: 13, role: .secondary)
    private var sideConstraints: [NSLayoutConstraint] = [], unifiedConstraints: [NSLayoutConstraint] = []
    private(set) var header: DiffHeader?

    private struct Source { var leftTitle = "", left = "", rightTitle = "", right = "", language = Language.plain }
    private var source = Source()
    /// The comparison on screen; nil while the first one of a file is being made.
    private var content: DiffContent?
    private var model = DiffLayout()
    /// The mode `model` was made for; behind `mode` while a change of it is being drawn.
    private var drawnMode = Mode.sideBySide
    /// The folds the reader opened, by the first old line they hid.
    private var opened: Set<Int> = []
    private var current = -1
    /// Where navigation continues from when the reader was taken to a row outside every change (a finding on an
    /// unchanged line): the changes around it are the next and the previous one.
    private var betweenRow: Int?
    private var pendingGoTo: Int?
    /// The file a message stands for can be opened in the editor, though not compared.
    private var messageOpens = false
    private var syncing = false
    /// The reader placed the caret after the last step from change to change, so it is the line they are at.
    private var caretIsLatest = false
    private var observers: [NSObjectProtocol] = []
    private var filledKey: [Int] = []
    /// While the text is replaced, a moving selection is not the reader's.
    private var filling = false

    /// What to show first once a comparison is there.
    private enum Arrival { case firstChange, lastChange, line(Int), place(ReadingPlace, old: DiffText?) }
    private var loading: (token: Int, arrival: Arrival, task: Task<Void, Never>)?
    private var token = 0

    /// `trailingItems`: the host's own actions, last in the header.
    /// `mode`: for a host that needs one of them whatever the reader last chose.
    public init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
                language: Language, settings: AppSettings, showsToolbar: Bool = true, trailingItems: [NSView] = [], mode: Mode? = nil) {
        self.settings = settings
        self.mode = mode ?? Self.preferredMode
        super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        Self.viewers.add(self)
        if showsToolbar { header = DiffHeader(viewer: self, actions: trailingItems) }
        build()
        show(title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle, right: right, language: language)
    }
    public required init?(coder: NSCoder) { fatalError() }
    deinit { MainActor.assumeIsolated { observers.forEach(NotificationCenter.default.removeObserver); loading?.task.cancel() } }

    /// Replaces what is compared and moves to the first change (or the last, for a host stepping backwards).
    /// `keepingPosition`: a new version of the file on show, so the reader stays at the lines they were looking at.
    /// `stats`: the lines added and removed, when the host knows them.
    public func show(title: String, leftTitle: String, left: String, rightTitle: String, right: String, language: Language,
                     stats: ChangedFileItem.Stats? = nil, atLastChange: Bool = false, keepingPosition: Bool = false) {
        if let reason = UncomparedFile.reason(old: left, new: right) {
            return showMessage(reason.message, title: title, stats: stats, canOpen: !right.isEmpty)
        }
        let place = keepingPosition ? readingPlace() : nil
        if !keepingPosition { staged = nil; inclusion = nil }
        source = Source(leftTitle: leftTitle, left: left, rightTitle: rightTitle, right: right, language: language)
        if !keepingPosition { opened = [] }
        body.isHidden = false; message.isHidden = true
        header?.show(path: title, stats: stats)
        load(then: place.map { arrival(keeping: $0) } ?? (atLastChange ? .lastChange : .firstChange))
    }

    /// Shows a sentence instead of a diff: a file that cannot be compared, or none selected. The header keeps the
    /// file's name, and the steps go on to the host's other files. `canOpen`: the file is there to open in the editor.
    public func showMessage(_ text: String, title: String = "", stats: ChangedFileItem.Stats? = nil, canOpen: Bool = false) {
        messageOpens = canOpen
        token += 1
        loading?.task.cancel(); loading = nil
        staged = nil; inclusion = nil
        source = Source(); content = nil; model = DiffLayout(); opened = []
        fill()
        message.stringValue = text
        body.isHidden = true; message.isHidden = text.isEmpty
        status = ""
        header?.show(path: title, stats: stats)
    }

    /// Nil while a diff is shown.
    public var messageForTesting: String? { body.isHidden ? message.stringValue : nil }
    public var newTextForTesting: String { content?.comparison.new.lines.joined(separator: "\n") ?? "" }
    /// The file the header names.
    public var headerPathForTesting: String? { header?.path }
    var titlesForTesting: [String] { [leftHeader.stringValue, rightHeader.stringValue] }
    /// Returns once the comparison being made is on screen.
    public func settleForTesting() async { await loading?.task.value }

    // MARK: Loading

    private func arrival(keeping place: ReadingPlace?) -> Arrival {
        if let loading, content == nil { return loading.arrival }
        guard let place else { return current < 0 ? .firstChange : .place(ReadingPlace(top: nil, offset: 0, change: changePlace()), old: content?.comparison.old) }
        return .place(place, old: content?.comparison.old)
    }

    private func load(then arrival: Arrival) {
        token += 1
        loading?.task.cancel(); loading = nil
        let request = DiffRequest(left: source.left, right: source.right, language: source.language, ignoresWhitespace: ignoresWhitespace)
        if let ready = DiffStore.ready(request) { return show(ready, arrival) }
        // The old text stays while a new version of the same file is compared; another file's must not.
        if case .place = arrival {} else {
            content = nil; model = DiffLayout()
            applyMode()
            fill()
        }
        let mine = token
        let task = Task { [weak self] in
            let made = await DiffStore.content(for: request)
            guard let self, mine == self.token, let loading = self.loading else { return }
            self.loading = nil
            self.show(made, loading.arrival)
        }
        loading = (mine, arrival, task)
        status = "Comparing…"
    }

    private func show(_ new: DiffContent, _ arrival: Arrival) {
        content = new
        readStaged()
        applyMode()
        fill()
        switch arrival {
        case .firstChange, .lastChange:
            scroll(toY: 0)
            var last = false
            if case .lastChange = arrival { last = true }
            if !model.hunks.isEmpty { goTo(last ? model.hunks.count - 1 : 0) }
        case .line(let line):
            scroll(toY: 0)
            reveal(newLine: line)
        case .place(let place, let old):
            restore(place, sameOld: old == new.comparison.old)
        }
    }

    // MARK: Building

    private func configure(_ tv: DiffTextView, scroll: NSScrollView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        // The view sizes itself from its rows, so text is laid out only as far down as the reader goes. Not from the
        // middle: the text system guesses the height of what it skipped, and scrolls when the guess was wrong.
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.layoutManager?.allowsNonContiguousLayout = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 1e7, height: 1e7)
        tv.textContainer?.lineFragmentPadding = 6
        tv.textContainerInset = NSSize(width: 0, height: DiffPaneContent.inset)
        tv.drawsBackground = true
        tv.usesFindBar = true
        tv.onOpenFold = { [weak self] in self?.openFold(at: $0) }
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
    }

    private func pane(_ v: ThemedView, header: ThemedLabel, gutter: DiffGutterView, scroll: NSScrollView) {
        let bar = ThemedView()
        bar.bottomBorder = true
        header.lineBreakMode = .byTruncatingMiddle
        gutter.onOpenFold = { [weak self] in self?.openFold(at: $0) }
        gutter.onToggleBox = { [weak self] in self?.toggleBox(atRow: $0, lineOnly: $1) }
        for c in [bar, gutter, scroll] as [NSView] { c.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(c) }
        header.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(header)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: v.topAnchor), bar.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: v.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 24),
            header.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -10),
            header.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            gutter.topAnchor.constraint(equalTo: bar.bottomAnchor), gutter.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            gutter.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: gutter.trailingAnchor), scroll.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        ])
    }

    private func build() {
        configure(leftView, scroll: leftScroll)
        configure(rightView, scroll: rightScroll)
        pane(leftPane, header: leftHeader, gutter: leftGutter, scroll: leftScroll)
        pane(rightPane, header: rightHeader, gutter: rightGutter, scroll: rightScroll)
        separator.fill = { $0.border }
        for v in [leftPane, separator, rightPane] { v.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(v) }
        NSLayoutConstraint.activate([
            leftPane.topAnchor.constraint(equalTo: body.topAnchor), leftPane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            leftPane.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            separator.topAnchor.constraint(equalTo: body.topAnchor), separator.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            rightPane.topAnchor.constraint(equalTo: body.topAnchor), rightPane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        sideConstraints = [
            separator.leadingAnchor.constraint(equalTo: leftPane.trailingAnchor), separator.widthAnchor.constraint(equalToConstant: 1),
            rightPane.leadingAnchor.constraint(equalTo: separator.trailingAnchor), rightPane.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            leftPane.widthAnchor.constraint(equalTo: rightPane.widthAnchor),
        ]
        unifiedConstraints = [leftPane.trailingAnchor.constraint(equalTo: body.trailingAnchor)]

        message.alignment = .center
        message.maximumNumberOfLines = 0
        message.lineBreakMode = .byWordWrapping
        message.cell?.usesSingleLineMode = false
        message.isHidden = true
        for v in [body, message] as [NSView] + (header.map { [$0] } ?? []) { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let top = header?.bottomAnchor ?? topAnchor
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: top), body.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            message.centerXAnchor.constraint(equalTo: body.centerXAnchor), message.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
        ])
        if let header {
            NSLayoutConstraint.activate([header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
                                         header.trailingAnchor.constraint(equalTo: trailingAnchor)])
        }

        func observe(_ name: Notification.Name, _ object: Any?, _ run: @escaping @MainActor (FileDiffView, Any?) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                let object = note.object
                MainActor.assumeIsolated { if let self { run(self, object) } }
            })
        }
        observe(ThemeRegistry.didChange, nil) { view, _ in view.themeDidChange() }
        for tv in [leftView, rightView] {
            observe(NSTextView.didChangeSelectionNotification, tv) { view, object in
                guard !view.filling else { return }
                view.selectionMoved(onHead: object as? NSTextView === view.headView)
            }
        }
        for (scroll, gutter, other) in [(leftScroll, leftGutter, rightScroll), (rightScroll, rightGutter, leftScroll)] {
            observe(NSView.boundsDidChangeNotification, scroll.contentView) { view, _ in
                gutter.needsDisplay = true
                view.sync(from: scroll, to: other)
            }
            // Never narrower or shorter than the visible area.
            observe(NSView.frameDidChangeNotification, scroll.contentView) { _, _ in scroll.documentView?.setFrameSize(.zero) }
        }
    }

    @objc public func toggleMode() { mode = mode == .sideBySide ? .unified : .sideBySide }

    private func applyMode() {
        let unified = mode == .unified
        NSLayoutConstraint.deactivate(unified ? sideConstraints : unifiedConstraints)
        NSLayoutConstraint.activate(unified ? unifiedConstraints : sideConstraints)
        rightPane.isHidden = unified; separator.isHidden = unified
        // A file converted from one line ending to the other says so: no line of the diff does.
        let endings = content?.comparison.endings
        let left = source.leftTitle + (endings.map { " · \($0.old.name)" } ?? "")
        let right = source.rightTitle + (endings.map { " · \($0.new.name)" } ?? "") + (inclusion.map { " · " + Self.summary($0) } ?? "")
        leftHeader.stringValue = unified ? "\(left)  →  \(right)" : left
        rightHeader.stringValue = right
        leftGutter.columns = unified ? [.old, .new] : [.old]
        rightGutter.columns = [.new]
    }

    // MARK: Content

    /// The page behind a message: the same as behind the code.
    public override func draw(_ dirtyRect: NSRect) {
        EditorTheme.current(for: effectiveAppearance).background.setFill()
        bounds.intersection(dirtyRect).fill()
    }

    /// Redraws with the new theme colours, keeping the scroll position; skipped when this theme is already shown.
    func themeDidChange() {
        let key = [ThemeRegistry.shared.generation, isDark ? 1 : 0]
        guard key != filledKey else { return }
        header?.redraw()
        redrawInPlace()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        themeDidChange()
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func sync(from: NSScrollView, to: NSScrollView) {
        guard !syncing, mode == .sideBySide else { return }
        syncing = true
        to.contentView.scroll(to: from.contentView.bounds.origin)
        to.reflectScrolledClipView(to.contentView)
        syncing = false
    }

    /// Folio line tints from the theme (added meadow, removed poppy, at low alpha over the paper), and a stronger one
    /// for the words that differ inside a changed line. Both viewers use the same ones: what only the old version has
    /// is poppy, what only the new one has is meadow.
    static func color(_ k: DiffRowKind, in t: ChromeTheme, strong: Bool = false) -> NSColor? {
        switch (k, strong) {
        case (.same, _): return nil
        case (.added, false): return FolioTool.addedLine(t)
        case (.added, true): return FolioTool.addedWord(t)
        case (.removed, false): return FolioTool.removedLine(t)
        case (.removed, true): return FolioTool.removedWord(t)
        case (.filler, _), (.fold, _): return FolioTool.fillerLine(t)
        }
    }

    /// Draws the same comparison again (another mode, theme, font or folding), leaving the reader where they are.
    private func redrawInPlace() {
        guard content != nil else { fill(); return }
        let kept = arrival(keeping: readingPlace())
        fill()
        switch kept {
        case .place(let place, let old): restore(place, sameOld: old == content?.comparison.old)
        default: if !model.hunks.isEmpty { goTo(0) }
        }
    }

    private func fill() {
        filledKey = [ThemeRegistry.shared.generation, isDark ? 1 : 0]
        drawnMode = mode
        model = content?.comparison.layout(mode, folding: !showsWholeFile, opened: opened) ?? DiffLayout()
        let theme = EditorTheme.current(for: effectiveAppearance), chrome = ChromeTheme.current(for: self)
        let font = NSFont(name: settings.fontName, size: settings.fontSize) ?? UI.Font.monoUI(settings.fontSize)
        let rowHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        let tab = max(1, settings.tabWidth)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = rowHeight; style.maximumLineHeight = rowHeight
        style.tabStops = []; style.defaultTabInterval = advance * CGFloat(tab)

        /// An upper bound of a line's width in columns; wide letters take two.
        func columns(_ text: String) -> Int {
            var n = 0
            for u in text.utf16 { n += u == 9 ? tab - n % tab : u >= 0x1100 ? 2 : 1 }
            return n
        }
        let label = UI.Font.ui(max(10, font.pointSize - 2))
        func render(_ lines: [DiffLine]) -> (NSAttributedString, DiffPaneContent, widest: Int) {
            var text = "", starts: [Int] = [], offset = 0, widest = 0
            starts.reserveCapacity(lines.count)
            for l in lines {
                starts.append(offset)
                text += l.text; text += "\n"
                offset += l.text.utf16.count + 1
                widest = max(widest, columns(l.text) + (l.note == nil ? 0 : 32))
            }
            let attr = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: theme.foreground, .paragraphStyle: style])
            attr.beginEditing()
            for (row, l) in lines.enumerated() {
                if l.kind == .fold {
                    attr.addAttributes([.font: label, .foregroundColor: chrome.secondaryText,
                                        .baselineOffset: (font.ascender + font.descender - label.ascender - label.descender) / 2 + 1],
                                       range: NSRange(location: starts[row], length: l.text.utf16.count))
                    continue
                }
                // Unchanged lines have a number in both versions and read the same in both.
                let tokens = l.new.map { ($0, content?.newTokens) } ?? l.old.map { ($0, content?.oldTokens) }
                if let (line, all) = tokens, let all, line < all.count {
                    for t in all[line] {
                        if let c = theme.colors[t.kind] {
                            attr.addAttribute(.foregroundColor, value: c, range: NSRange(location: starts[row] + t.range.location, length: t.range.length))
                        }
                    }
                }
                if !l.spans.isEmpty, let strong = Self.color(l.kind, in: chrome, strong: true) {
                    for span in l.spans { attr.addAttribute(.backgroundColor, value: strong, range: NSRange(location: starts[row] + span.lowerBound, length: span.count)) }
                }
            }
            attr.endEditing()
            return (attr, DiffPaneContent(lines: lines, starts: starts, tints: lines.map { Self.color($0.kind, in: chrome) }, rowHeight: rowHeight), widest)
        }
        let panes = [(render(model.left), leftView, leftGutter), (render(mode == .unified ? [] : model.right), rightView, rightGutter)]
        let width = CGFloat(panes.map(\.0.widest).max() ?? 0) * advance + 24
        filling = true
        for ((text, rows, _), tv, gutter) in panes {
            tv.backgroundColor = theme.background
            tv.enclosingScrollView?.backgroundColor = theme.background
            tv.insertionPointColor = theme.foreground
            tv.selectedTextAttributes = [.backgroundColor: theme.selection]
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            // A new storage, not new text in the old one: that takes seconds when both are long.
            tv.layoutManager?.replaceTextStorage(NSTextStorage(attributedString: text))
            tv.content = rows
            tv.contentWidth = width   // the same on both sides, so they scroll together to the end
            tv.setFrameSize(.zero)
            gutter.font = UI.Font.monoUI(max(9, font.pointSize - 2))
            gutter.content = rows
            gutter.markedRow = nil
        }
        updateBoxes()
        current = -1
        betweenRow = nil
        pendingGoTo = nil
        filling = false
        if headSelectionActive { headSelectionActive = false; onHeadLineSelected?(nil) }
        caretIsLatest = false
        status = countText
    }

    private func openFold(at row: Int) {
        guard model.left.indices.contains(row), let hidden = model.left[row].hidden else { return }
        opened.insert(hidden.old.lowerBound)
        redrawInPlace()
    }

    // MARK: What goes in the commit

    private func readStaged() {
        // The comparison on show is not yet the one of these versions.
        guard loading == nil else { return }
        inclusion = staged.flatMap { text in
            guard let content, !ignoresWhitespace, !content.comparison.hunks.isEmpty else { return nil }
            return PartialChanges(content.comparison, old: source.left, new: source.right, staged: text)
        }
        applyMode()
        updateBoxes()
    }

    static func summary(_ changes: PartialChanges) -> String {
        switch changes.state {
        case .none: return "not in the commit"
        case .all: return "all in the commit"
        case .some:
            let whole = (0..<changes.count).filter { changes.state(ofChange: $0) == .all }.count
            return whole == 0 || changes.count == 1 ? "partly in the commit" : "\(whole) of \(changes.count) changes in the commit"
        }
    }

    private func updateBoxes() {
        let shown = inclusion != nil
        leftGutter.box = shown && drawnMode == .unified ? { [weak self] in self?.box(atRow: $0) } : nil
        rightGutter.box = shown && drawnMode == .sideBySide ? { [weak self] in self?.box(atRow: $0) } : nil
        for tv in [leftView, rightView] { tv.lineItems = shown ? { [weak self, weak tv] in tv.flatMap { self?.lineItems(in: $0) } ?? [] } : nil }
    }

    /// The changed lines of a row: side by side, a removed one and an added one may be next to each other.
    private func changedLines(atRow row: Int) -> [(old: Int?, new: Int?)] {
        guard model.left.indices.contains(row), headRows.indices.contains(row) else { return [] }
        var lines: [(old: Int?, new: Int?)] = []
        if model.left[row].kind == .removed { lines.append((model.left[row].old, nil)) }
        if headRows[row].kind == .added { lines.append((nil, headRows[row].new)) }
        return lines
    }

    /// The first row of a change has the box of all of it; the others have one for their line, in sight when only a part
    /// of the change is in.
    func box(atRow row: Int) -> DiffGutterView.Box? {
        guard let inclusion, let change = model.hunks.firstIndex(where: { $0.contains(row) }) else { return nil }
        let all = inclusion.state(ofChange: change)
        if row == model.hunks[change].lowerBound { return .init(state: all == .none ? .off : all == .all ? .on : .mixed, stays: true) }
        let lines = changedLines(atRow: row).compactMap { inclusion.isIncluded(old: $0.old, new: $0.new) }
        guard !lines.isEmpty else { return nil }
        let state: NSControl.StateValue = inclusion.isOutdated(change: change) || Set(lines).count == 2 ? .mixed : lines[0] ? .on : .off
        return .init(state: state, stays: all == .some)
    }

    func toggleBox(atRow row: Int, lineOnly: Bool = false) {
        guard var changes = inclusion, let box = box(atRow: row), let change = model.hunks.firstIndex(where: { $0.contains(row) }) else { return }
        if row == model.hunks[change].lowerBound, !lineOnly {
            changes.set(change: change, to: box.state != .on)
        } else {
            let lines = changedLines(atRow: row)
            let on = !lines.allSatisfy { changes.isIncluded(old: $0.old, new: $0.new) == true }
            for line in lines { changes.set(old: line.old, new: line.new, to: on) }
        }
        include(changes)
    }

    private func include(_ changes: PartialChanges) {
        inclusion = changes
        staged = changes.text   // reads the same changes back from it
        inclusion = changes
        applyMode()
        leftGutter.needsDisplay = true; rightGutter.needsDisplay = true
        onInclude?(changes)
    }

    /// The changed rows a selection touches.
    private func selectedChanges(in view: DiffTextView) -> [(old: Int?, new: Int?)] {
        guard !view.content.lines.isEmpty else { return [] }
        let selection = view.selectedRange()
        let first = view.content.row(containing: selection.location), last = view.content.row(containing: max(selection.location, NSMaxRange(selection) - 1))
        return (first...last).flatMap(changedLines(atRow:))
    }

    private func lineItems(in view: DiffTextView) -> [NSMenuItem] {
        guard let inclusion else { return [] }
        let states = selectedChanges(in: view).compactMap { inclusion.isIncluded(old: $0.old, new: $0.new) }
        let lines = states.count == 1 ? "Line" : "Lines"
        return [(false, "Include \(lines) in Commit", #selector(includeLines(_:))), (true, "Leave \(lines) Out of Commit", #selector(leaveOutLines(_:)))].compactMap { state, title, action in
            guard states.contains(state) else { return nil }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.representedObject = view
            return item
        }
    }
    @objc private func includeLines(_ sender: NSMenuItem) { setSelected(sender, true) }
    @objc private func leaveOutLines(_ sender: NSMenuItem) { setSelected(sender, false) }
    private func setSelected(_ sender: NSMenuItem, _ on: Bool) {
        guard let view = sender.representedObject as? DiffTextView, var changes = inclusion else { return }
        for line in selectedChanges(in: view) { changes.set(old: line.old, new: line.new, to: on) }
        include(changes)
    }

    // MARK: Commenting

    /// The text view showing the head (new) version: the only pane when unified, the right pane side by side.
    private var headView: DiffTextView { drawnMode == .unified ? leftView : rightView }
    private var headRows: [DiffLine] { drawnMode == .unified ? model.left : model.right }

    /// The one-based head line shown on a row of the head pane, or nil for rows that are not on the head side
    /// (deleted lines and fillers) or out of range.
    public func headLine(atRow row: Int) -> Int? {
        guard headRows.indices.contains(row), let new = headRows[row].new else { return nil }
        return new + 1
    }

    private func selectionMoved(onHead: Bool) {
        headSelectionActive = onHead
        caretIsLatest = onHead
        let line = selectedHeadLine
        (drawnMode == .unified ? leftGutter : rightGutter).markedRow = line == nil ? nil : headView.content.row(containing: headView.selectedRange().location)
        onHeadLineSelected?(line)
    }

    /// The head line under the selection, when the selection was made on the head side.
    public var selectedHeadLine: Int? {
        guard headSelectionActive, !headView.lineStarts.isEmpty else { return nil }
        return headLine(atRow: headView.content.row(containing: headView.selectedRange().location))
    }

    // MARK: Editor

    var canOpenInEditor: Bool {
        onOpenInEditor != nil && (body.isHidden ? messageOpens : !(content?.comparison.new.lines.isEmpty ?? true))
    }

    func openInEditor() { if let line = lineForEditor { onOpenInEditor?(line) } }

    /// The line of the new version the reader is at: the one with the caret if they placed it since the last step, else
    /// the change they are on, else the first one on screen. For removed lines, the one that follows them.
    public var lineForEditor: Int? {
        guard canOpenInEditor else { return nil }
        if body.isHidden { return 1 }
        if caretIsLatest, let line = selectedHeadLine { return line }
        let row = betweenRow ?? (model.hunks.indices.contains(current) ? model.hunks[current].lowerBound : rowAtTop() ?? 0)
        for r in headRows.indices where r >= row {
            if let new = headRows[r].new ?? headRows[r].hidden?.new.lowerBound { return new + 1 }
        }
        return content.map { $0.comparison.new.lines.count }
    }

    // MARK: Navigation

    /// The lines of a row in both versions.
    private typealias LineNumbers = (old: Int?, new: Int?)
    /// The first row on screen and how far from the top it is drawn, and the row next and previous continue from.
    private struct ReadingPlace { var top: LineNumbers?, offset: CGFloat, change: LineNumbers? }

    private func changePlace() -> LineNumbers? {
        (betweenRow ?? (model.hunks.indices.contains(current) ? model.hunks[current].lowerBound : nil)).map(numbers)
    }

    private func readingPlace() -> ReadingPlace? {
        guard leftScroll.contentView.bounds.height > 0, let row = rowAtTop() else { return nil }
        return ReadingPlace(top: numbers(row), offset: leftScroll.contentView.bounds.minY - leftView.content.top(of: row), change: changePlace())
    }

    /// `sameOld`: the old version did not change, so its line numbers still name the same lines; the new version's may
    /// have moved.
    private func restore(_ place: ReadingPlace, sameOld: Bool) {
        let change = place.change.flatMap { self.row($0, preferOld: sameOld) }
        if let change { settle(at: change) }
        if let top = place.top, let row = self.row(top, preferOld: sameOld) {
            scroll(toY: leftView.content.top(of: row) + place.offset)
        } else if place.top == nil, current >= 0 {
            goTo(current)
        }
    }

    private func numbers(_ row: Int) -> LineNumbers {
        if let hidden = model.left[row].hidden { return (hidden.old.lowerBound, hidden.new.lowerBound) }
        return (model.left[row].old, headRows[row].new)
    }

    /// The row showing that line, or the nearest one before it when the line is gone.
    private func row(_ line: LineNumbers, preferOld: Bool) -> Int? {
        func last(_ rows: [DiffLine], _ number: (DiffLine) -> Int?, upTo line: Int) -> Int? { rows.lastIndex { number($0).map { $0 <= line } ?? false } }
        if let old = line.old, preferOld || line.new == nil { return last(model.left, { $0.old ?? $0.hidden?.old.lowerBound }, upTo: old) }
        return line.new.flatMap { last(headRows, { $0.new ?? $0.hidden?.new.lowerBound }, upTo: $0) }
    }

    private func rowAtTop() -> Int? { model.left.isEmpty ? nil : leftView.content.row(at: leftScroll.contentView.bounds.minY) }

    private func scroll(toY y: CGFloat, x: CGFloat? = nil) {
        let visible = leftScroll.contentView.bounds
        leftScroll.contentView.scroll(to: NSPoint(x: x ?? visible.minX, y: max(0, min(y, leftView.frame.height - visible.height))))
        leftScroll.reflectScrolledClipView(leftScroll.contentView)
    }

    /// Scrolls a row to a comfortable distance from the top.
    private func scroll(toRow row: Int) {
        scroll(toY: leftView.content.top(of: row) - max(40, leftScroll.contentView.bounds.height / 4), x: 0)
    }

    /// Makes `row` the place next and previous continue from.
    private func settle(at row: Int) {
        current = model.hunks.firstIndex { $0.contains(row) } ?? -1
        betweenRow = current < 0 ? row : nil
        status = countText
    }

    private var countText: String {
        let count = model.hunks.count
        if count == 0 { return content?.comparison.statusWithoutChanges ?? "" }
        return current >= 0 ? "Change \(current + 1) of \(count)" : "\(count) change\(count == 1 ? "" : "s")"
    }

    private func goTo(_ idx: Int) {
        guard !model.hunks.isEmpty, idx >= 0 else { return }
        betweenRow = nil
        caretIsLatest = false
        current = (idx + model.hunks.count) % model.hunks.count
        status = countText
        // Not laid out yet: place it once the pane has its height.
        guard leftScroll.contentView.bounds.height > 0 else { pendingGoTo = current; needsLayout = true; return }
        pendingGoTo = nil
        scroll(toRow: model.hunks[current].lowerBound)
    }

    public override func layout() {
        super.layout()
        if let p = pendingGoTo, leftScroll.contentView.bounds.height > 0 { goTo(p) }
    }

    /// Scrolls to a line of the new version (1-based) and puts the caret there, e.g. the line a review finding is about, opening
    /// the fold it is in. Returns false when the line is not in the diff.
    @discardableResult
    public func reveal(newLine: Int) -> Bool {
        if let loading, content == nil {
            guard newLine >= 1, newLine <= DiffText(source.right).lines.count else { return false }
            self.loading = (loading.token, .line(newLine), loading.task)
            return true
        }
        let line = newLine - 1   // rows count from 0
        if let fold = model.left.first(where: { $0.hidden?.new.contains(line) == true })?.hidden {
            opened.insert(fold.old.lowerBound)
            fill()
        }
        guard let row = headRows.firstIndex(where: { $0.new == line }) else { return false }
        pendingGoTo = nil
        settle(at: row)
        scroll(toRow: row)
        headView.setSelectedRange(NSRange(location: headView.lineStarts[row], length: 0))
        selectionMoved(onHead: true)
        return true
    }

    @objc public func nextChange() { step(forward: true) }
    @objc public func previousChange() { step(forward: false) }

    private func step(forward: Bool) {
        guard loading == nil || content != nil else { return }   // the diff is on its way
        let target: Int?
        if let row = betweenRow {
            target = forward ? model.hunks.firstIndex { $0.lowerBound > row } : model.hunks.lastIndex { $0.lowerBound < row }
        } else if current < 0 {
            target = forward ? 0 : nil
        } else {
            target = current + (forward ? 1 : -1)
        }
        if let target, model.hunks.indices.contains(target) { goTo(target); return }
        if let onNavigatePastEnd { onNavigatePastEnd(forward) } else { goTo(forward ? 0 : model.hunks.count - 1) }
    }
}
