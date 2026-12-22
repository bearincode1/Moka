import AppKit
import MokaCore

/// The whole value of the selected cell, beside the grid: long text, JSON and lines are read and edited here.
@MainActor
final class ValuePane: ThemedView, NSTextViewDelegate {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private lazy var formatButton = FolioIconButton(symbol: "curlybraces", tip: "Format JSON", target: self, action: #selector(toggleFormat))
    private lazy var closeButton = FolioIconButton(symbol: "xmark", tip: "Hide the Value Editor", target: self, action: #selector(closeTapped))
    private let text = NSTextView()
    private let scroll = NSScrollView()
    var onClose: (() -> Void)?
    /// The text the user typed for the cell shown.
    var onCommit: ((_ text: String, _ initial: String) -> Void)?
    /// Leaves the value editor and goes back to the cells.
    var onLeave: (() -> Void)?

    private var value: String?
    private var formatted = false
    private var isJSON = false
    private var editable = false
    private(set) var touched = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        titleLabel.font = UI.Font.monoUI(12, .medium)
        titleLabel.textColor = DBChrome.text
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = UI.Font.ui(UI.Font.caption)
        detailLabel.textColor = DBChrome.secondary
        detailLabel.lineBreakMode = .byTruncatingTail
        for l in [titleLabel, detailLabel] { l.setContentCompressionResistancePriority(.init(1), for: .horizontal) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [titleLabel, detailLabel, spacer, formatButton, closeButton])
        bar.spacing = UI.Space.s
        bar.setCustomSpacing(2, after: formatButton)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: UI.Space.s, bottom: 0, right: UI.Space.xs)
        bar.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let box = ThemedView()
        box.fill = { $0.panel }
        box.bottomBorder = true
        for v in [box, scroll, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        box.addSubview(bar)
        addSubview(box); addSubview(scroll)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.drawsBackground = false
        text.insertionPointColor = DBChrome.text
        text.delegate = self
        text.setAccessibilityLabel("Value")
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor), box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.heightAnchor.constraint(equalToConstant: DataGridView.headerHeight),
            bar.leadingAnchor.constraint(equalTo: box.leadingAnchor), bar.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            bar.topAnchor.constraint(equalTo: box.topAnchor), bar.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: box.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        show(title: "", detail: "Select a cell to see its value.", value: "", type: "", editable: false, font: UI.Font.monoUI(12))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Indents JSON; nil when `s` is not a JSON object or list.
    static func prettyJSON(_ s: String) -> String? {
        guard let first = s.first(where: { !$0.isWhitespace }), first == "{" || first == "[", s.utf8.count < 5_000_000,
              let json = JSONLite.pretty(s) else { return nil }
        return json
    }

    func show(title: String, detail: String, value: String?, type: String, editable: Bool, font: NSFont) {
        titleLabel.stringValue = title
        titleLabel.isHidden = title.isEmpty
        detailLabel.stringValue = detail
        detailLabel.toolTip = detail
        self.value = value
        self.editable = editable
        text.font = font
        let pretty = value.flatMap(Self.prettyJSON)
        isJSON = pretty != nil
        // Spaces mean nothing in a JSON column; in a text column an edit would store them, so there the user asks for it.
        formatted = isJSON && (!editable || type.lowercased().contains("json"))
        render()
    }

    private func render() {
        text.string = (formatted ? value.flatMap(Self.prettyJSON) : nil) ?? value ?? "NULL"
        text.textColor = value == nil ? DBChrome.muted : DBChrome.text
        text.isEditable = editable
        text.undoManager?.removeAllActions(withTarget: text)
        touched = false
        formatButton.isHidden = !isJSON
        formatButton.tint = formatted ? { $0.accent } : nil
        text.scroll(.zero)
    }

    @objc private func toggleFormat() { commit(); formatted.toggle(); render() }
    @objc private func closeTapped() { commit(); onClose?() }

    func focusText() {
        window?.makeFirstResponder(text)
        if value == nil, editable { text.selectAll(nil) }
    }
    var hasFocus: Bool { window?.firstResponder === text }
    var textForTesting: NSTextView { text }

    /// Hands over what was typed; nothing when the user did not type.
    func commit() {
        guard touched else { return }
        touched = false
        let typed = text.string
        let before = value ?? ""
        value = typed
        onCommit?(typed, before)
    }

    func textDidChange(_ notification: Notification) {
        if !touched { text.textColor = DBChrome.text }
        touched = true
    }
    func textDidEndEditing(_ notification: Notification) { commit() }
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if touched { render() }
        onLeave?()
        return true
    }
}
