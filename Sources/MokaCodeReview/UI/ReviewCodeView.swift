import AppKit
import MokaCore
import MokaEditor
import MokaGit

/// The review view of a file: the request's code in the editor itself, unified or side by side with the merge base,
/// with AI findings as cards under their lines and an inline composer for the reviewer's own comments.
@MainActor public final class ReviewCodeView: NSView {
    public enum Mode: String, CaseIterable { case unified, sideBySide }

    public var onAddComment: ((_ startLine: Int, _ endLine: Int, _ body: String) -> Void)?
    public var onStatus: ((String, FindingStatus, String?) -> Void)?
    public var onEdit: ((ReviewFinding) -> Void)?

    private let head = CodeEditorView(language: .plain, settings: AppSettings())
    private let base = CodeEditorView(language: .plain, settings: AppSettings())
    private let split = ThemedSplitView()
    private var mode: Mode = .unified
    private var findings: [ReviewFinding] = []
    private var composer: ClosedRange<Int>?
    private var syncing = false
    private var observers: [NSObjectProtocol] = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(base)
        split.addArrangedSubview(head)
        split.translatesAutoresizingMaskIntoConstraints = false
        addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for editor in [base, head] { editor.textView.isEditable = false }
        head.onCommentRequested = { [weak self] line in self?.commentRequested(line: line) }
        base.isHidden = true
        syncScrolling()
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// The two sides scroll together in side-by-side mode.
    private func syncScrolling() {
        let clips = [head, base].compactMap { $0.textView.enclosingScrollView?.contentView }
        for clip in clips {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.mode == .sideBySide, !self.syncing else { return }
                        self.syncing = true
                        let y = clip.bounds.origin.y
                        for other in clips where other !== clip {
                            var origin = other.bounds.origin
                            origin.y = y
                            other.scroll(to: origin)
                            other.enclosingScrollView?.reflectScrolledClipView(other)
                        }
                        self.syncing = false
                    }
                })
        }
    }

    // MARK: State

    public func update(head headText: String, base baseText: String, findings: [ReviewFinding],
                       language: Language, settings: AppSettings, mode: Mode) {
        self.mode = mode
        self.findings = findings.filter(\.anchored)
        if head.text != headText { head.text = headText }
        if base.text != baseText { base.text = baseText }
        head.language = language
        base.language = language
        head.apply(settings: settings)
        base.apply(settings: settings)
        head.setLineChanges(GitRepository.lineChanges(old: baseText, new: headText))
        base.isHidden = mode == .unified
        applyAnnotations()
    }

    public var annotationCount: Int { findings.count + (composer == nil ? 0 : 1) }
    public var composerRange: ClosedRange<Int>? { composer }
    public var baseIsHidden: Bool { base.isHidden }
    public var headEditor: CodeEditorView { head }

    /// Starts a comment on a range of head lines (1-based); the composer appears under the last line of the range.
    public func beginComment(startLine: Int, endLine: Int) {
        composer = min(startLine, endLine)...max(startLine, endLine)
        applyAnnotations()
    }

    @discardableResult
    public func submitComment(_ body: String) -> Bool {
        guard let range = composer else { return false }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        onAddComment?(range.lowerBound, range.upperBound, text)
        composer = nil
        applyAnnotations()
        return true
    }

    public func cancelComment() {
        composer = nil
        applyAnnotations()
    }

    /// The gutter "+" was clicked on a zero-based line: cover the selection when it includes that line.
    private func commentRequested(line: Int) {
        let selection = head.selectedLines
        if selection.contains(line) {
            beginComment(startLine: selection.lowerBound + 1, endLine: selection.upperBound + 1)
        } else {
            beginComment(startLine: line + 1, endLine: line + 1)
        }
    }

    private func applyAnnotations() {
        var items = findings.map { finding -> EditorAnnotation in
            let card = FindingBlockView(finding: finding, expanded: true, collapsible: false, showsLocation: false,
                                        wrapWidth: 560, canOpen: false)
            card.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
            card.onEdit = { [weak self] in self?.onEdit?(finding) }
            return EditorAnnotation(line: max(0, finding.line - 1), view: card)
        }
        if let range = composer {
            let view = ReviewComposerView(frame: .zero)
            view.configure(start: range.lowerBound, end: range.upperBound)
            view.onSubmit = { [weak self] body in _ = self?.submitComment(body) }
            view.onCancel = { [weak self] in self?.cancelComment() }
            items.append(EditorAnnotation(line: max(0, range.upperBound - 1), view: view))
        }
        head.setAnnotations(items)
    }
}

/// The inline composer under a line selection.
@MainActor final class ReviewComposerView: NSView {
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let title = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let text = NSTextView()
    private let errorLabel = lineLabel(font: RV.sans(UI.Font.caption), color: RV.red)
    private let hint = lineLabel("⌘↩ to add", font: RV.mono(10), color: RV.dim)
    private var addButton: FolioButton?
    private var cancelButton: FolioButton?
    /// What the user has typed so far.
    var draft: String { text.string }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        text.isRichText = false
        text.font = RV.sans(UI.Font.base)
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 4, height: 6)
        let scroll = FlatScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let add = FolioButton(title: "Add comment", style: .primary, compact: true, target: self, action: #selector(submit))
        let cancel = FolioButton(title: "Cancel", style: .secondary, compact: true, target: self, action: #selector(cancel))
        addButton = add; cancelButton = cancel
        errorLabel.isHidden = true
        errorLabel.lineBreakMode = .byTruncatingTail
        let hint = self.hint
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [add, cancel, spacer, hint])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        let stack = NSStackView(views: [title, scroll, errorLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 72),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
        fixedWidth.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private lazy var fixedWidth = widthAnchor.constraint(equalToConstant: 560)
    /// Lets a host that gives the composer the whole row size it instead of the editor's fixed width.
    func fillsWidth() { fixedWidth.isActive = false }

    /// `submitTitle` names the action ("Post comment" where it goes to the forge at once); `location` is shown
    /// before the line, for a composer that is not under the line it is about.
    func configure(start: Int, end: Int, submitTitle: String = "Add comment", location: String? = nil) {
        let s = NSMutableAttributedString()
        s.append(RV.attributed("✎ ", RV.mono(11), RV.accent))
        let place = location.map { "\($0) · " } ?? ""
        s.append(RV.attributed(place + (start == end ? "Comment on line \(end)" : "Comment on lines \(start)–\(end)"),
                               RV.mono(11), RV.secondary))
        title.attributedStringValue = s
        addButton?.title = submitTitle
        hint.stringValue = "⌘↩ to " + (submitTitle == "Add comment" ? "add" : "post")
        text.string = ""
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(self?.text) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        t.panel.setFill(); path.fill()
        t.accent.withAlphaComponent(0.6).setStroke(); path.lineWidth = 1; path.stroke()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "\r" { submit(); return true }
        return super.performKeyEquivalent(with: event)
    }

    /// While a post is in flight the draft stays and cannot be sent twice.
    func setBusy(_ busy: Bool) {
        addButton?.isEnabled = !busy
        text.isEditable = !busy
        if busy { errorLabel.isHidden = true }
    }

    /// Keeps the draft and says why it was not posted.
    func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    func focusText() { window?.makeFirstResponder(text) }
    func setDraft(_ value: String) { text.string = value }

    @objc private func submit() { guard addButton?.isEnabled ?? true else { return }; onSubmit?(text.string) }
    @objc private func cancel() { onCancel?() }
}
