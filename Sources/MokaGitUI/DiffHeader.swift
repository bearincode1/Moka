import AppKit
import MokaCore

/// The one bar above every diff in the app: the file on the left, then the steps from change to change, how the diff is
/// drawn, Open in Editor and, last, what the host can do with the file.
@MainActor final class DiffHeader: ThemedView {
    static let height: CGFloat = 36
    private weak var viewer: FileDiffView?
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let count = ThemedLabel("", size: 11, role: .secondary)
    let previous, next, options, open: FolioIconButton
    let mode: QuietSegmentedControl
    /// The host's own actions, after the shared ones.
    private let actions = NSStackView()
    private(set) var path = ""
    private var stats: ChangedFileItem.Stats?

    init(viewer: FileDiffView, actions items: [NSView]) {
        self.viewer = viewer
        previous = FolioIconButton(symbol: "arrow.up", tip: "Previous Change (⇧F7)", target: viewer, action: #selector(FileDiffView.previousChange))
        next = FolioIconButton(symbol: "arrow.down", tip: "Next Change (F7)", target: viewer, action: #selector(FileDiffView.nextChange))
        mode = QuietSegmentedControl(symbols: [("rectangle.split.2x1", "Side by Side"), ("rectangle.grid.1x2", "Unified")])
        options = FolioIconButton(symbol: "slider.horizontal.3", tip: "Diff Options", target: nil, action: nil)
        open = FolioIconButton(symbol: "arrow.up.forward.square", tip: "Open in Editor", target: nil, action: nil)
        super.init(frame: .zero)
        fill = { $0.editor }
        bottomBorder = true
        options.target = self; options.action = #selector(showOptions)
        open.target = self; open.action = #selector(openInEditor)
        mode.onSelect = { [weak viewer] in viewer?.mode = $0 == 0 ? .sideBySide : .unified }
        title.lineBreakMode = .byTruncatingHead
        title.cell?.usesSingleLineMode = true
        title.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        title.setAccessibilityIdentifier("diff-file")
        count.setAccessibilityIdentifier("diff-count")
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let names = NSStackView(views: [icon, title])
        names.spacing = UI.Space.s
        let steps = NSStackView(views: [count, previous, next])
        steps.spacing = 2
        steps.setCustomSpacing(UI.Space.s, after: count)
        actions.spacing = UI.Space.xs
        for item in items { actions.addArrangedSubview(item) }
        actions.isHidden = items.isEmpty
        let right = NSStackView(views: [steps, mode, options, open, actions])
        right.spacing = UI.Space.xs
        right.setCustomSpacing(UI.Space.s, after: steps)
        right.setCustomSpacing(UI.Space.s, after: open)
        for s in [names, right] {
            s.orientation = .horizontal; s.alignment = .centerY
            s.translatesAutoresizingMaskIntoConstraints = false
            addSubview(s)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            icon.widthAnchor.constraint(equalToConstant: 16),
            names.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.m), names.centerYAnchor.constraint(equalTo: centerYAnchor),
            names.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -UI.Space.s),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UI.Space.s), right.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        let key = String(UnicodeScalar(NSF7FunctionKey)!)
        next.keyEquivalent = key; next.keyEquivalentModifierMask = []
        previous.keyEquivalent = key; previous.keyEquivalentModifierMask = [.shift]
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(path: String, stats: ChangedFileItem.Stats?) {
        self.path = path; self.stats = stats
        redraw()
        update()
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); redraw() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); redraw() }

    /// The name in ink, its folder quieter, and the lines added and removed when the host knows them.
    func redraw() {
        let t = ChromeTheme.current(for: self)
        icon.image = path.isEmpty ? nil : FileIcon.image(for: path, in: self)
        icon.isHidden = path.isEmpty
        let folder = (path as NSString).deletingLastPathComponent
        let text = NSMutableAttributedString()
        if !folder.isEmpty {
            text.append(NSAttributedString(string: folder + "/", attributes: [.font: UI.Font.ui(13), .foregroundColor: t.mutedText]))
        }
        text.append(NSAttributedString(string: (path as NSString).lastPathComponent, attributes: [.font: UI.Font.ui(13, .medium), .foregroundColor: t.text]))
        if let stats { text.append(ChangeStats.text(added: stats.added, removed: stats.removed, in: t)) }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingHead   // the name stays readable when the folder does not fit
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        title.attributedStringValue = text
        title.toolTip = path
    }

    /// Follows what the viewer shows: its change count, how it draws, and whether there is a file to open.
    func update() {
        guard let viewer else { return }
        count.stringValue = viewer.status
        count.isHidden = viewer.status.isEmpty
        mode.select(viewer.mode == .sideBySide ? 0 : 1, notify: false)
        let stepping = viewer.changeCount > 0 || viewer.onNavigatePastEnd != nil
        previous.isEnabled = stepping; next.isEnabled = stepping
        open.isHidden = viewer.onOpenInEditor == nil
        open.isEnabled = viewer.canOpenInEditor
        options.state = viewer.ignoresWhitespace || viewer.showsWholeFile ? .on : .off
    }

    // MARK: Actions

    @objc private func openInEditor() { viewer?.openInEditor() }

    @objc private func showOptions() {
        optionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: options.isFlipped ? options.bounds.maxY + 4 : -4), in: options)
    }

    func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ on: Bool, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        add("Ignore Whitespace", viewer?.ignoresWhitespace == true, #selector(toggleWhitespace))
        add("Show Unchanged Lines", viewer?.showsWholeFile == true, #selector(toggleWholeFile))
        return menu
    }
    @objc private func toggleWhitespace() { viewer?.ignoresWhitespace.toggle() }
    @objc private func toggleWholeFile() { viewer?.showsWholeFile.toggle() }

    /// F7 belongs to the diff the user is in when a window shows more than one.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        var view = window?.firstResponder as? NSView
        while let here = view, !(here is FileDiffView) { view = here.superview }
        if let focused = view, focused !== viewer { return false }
        return super.performKeyEquivalent(with: event)
    }
}

/// "+12 −3" after a file's name, in the inks of added and removed lines.
@MainActor public enum ChangeStats {
    public static func text(added: Int, removed: Int, in t: ChromeTheme, size: CGFloat = 11, leadingGap: Bool = true) -> NSAttributedString {
        let s = NSMutableAttributedString(string: (leadingGap ? "  " : "") + "+\(added)", attributes: [.font: UI.Font.monoUI(size), .foregroundColor: t.meadow])
        s.append(NSAttributedString(string: " −\(removed)", attributes: [.font: UI.Font.monoUI(size), .foregroundColor: t.poppy]))
        return s
    }
}
